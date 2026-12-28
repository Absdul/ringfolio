//! Keeps a free-signed Ringfolio install from expiring.
//!
//! A free Apple ID signs apps for seven days. This signs the same package again every few days
//! and installs it over the app, so its data stays. It refuses to install anything that has
//! lost the Apple Health permission, has a different app ID, or is older than what is on the phone.
//!
//! The Apple ID password is never stored. The login session and signing key live in the Mac's
//! Keychain; everything else is in ~/Library/Application Support/RingfolioResign.

mod rules;

use idevice::{
    IdeviceService,
    installation_proxy::InstallationProxyClient,
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection, UsbmuxdDevice},
};
use isideload::{
    anisette::{AnisetteClientInfo, AnisetteDataGenerator, remote_v3::RemoteV3AnisetteProvider},
    auth::{
        apple_account::{AppToken, AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse},
        grandslam::GrandSlam,
    },
    dev::{certificates::DevelopmentCertificate, developer_session::DeveloperSession, devices::DevicesApi},
    sideload::{
        SideloaderBuilder, TeamSelection,
        builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior},
        sideloader::Sideloader,
    },
    util::{
        callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox},
        device::IdeviceInfo,
        keyring_storage::KeyringStorage,
        storage::SideloadingStorage,
    },
};
use rootcause::prelude::*;
use rules::{Installed, Signed, State};
use std::{
    fs,
    io::{IsTerminal, Write},
    path::{Path, PathBuf},
    process::Command,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::sync::RwLock;

const SERVICE: &str = "ringfolio-resign";
const AGENT: &str = "io.github.ringfolio.resign";
const ANISETTE: &str = "https://ani.iloader.app";
const LIMIT: Duration = Duration::from_secs(10 * 60);

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}
fn home() -> PathBuf {
    let dir = PathBuf::from(std::env::var("HOME").expect("HOME is not set"))
        .join("Library/Application Support/RingfolioResign");
    fs::create_dir_all(&dir).ok();
    dir
}
fn package() -> PathBuf {
    home().join("Ringfolio.ipa")
}
fn store() -> KeyringStorage {
    KeyringStorage::new(SERVICE.to_string())
}
fn load_state() -> State {
    fs::read(home().join("state.json")).ok().and_then(|d| serde_json::from_slice(&d).ok()).unwrap_or_default()
}
fn save_state(s: &State) -> Result<(), Report> {
    let part = home().join("state.json.part");
    fs::write(&part, serde_json::to_vec_pretty(s)?)?;
    fs::rename(part, home().join("state.json"))?;
    Ok(())
}
fn notify(text: &str) {
    let script = format!("display notification {:?} with title \"Ringfolio\"", text);
    Command::new("/usr/bin/osascript").args(["-e", &script]).status().ok();
}
fn ask(question: &str) -> String {
    print!("{question} ");
    std::io::stdout().flush().ok();
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).ok();
    line.trim().to_string()
}

// ── Apple account ──

fn anisette() -> Result<RemoteV3AnisetteProvider, Report> {
    // Same identity iloader presents; Apple rejects older ones.
    Ok(RemoteV3AnisetteProvider::default_provider()?
        .set_url(ANISETTE)
        .set_storage(Box::new(store()))
        .set_client_info_override(Some(AnisetteClientInfo {
            client_info: "<MacBookPro17,1> <Mac OS X;27.2.1;26B131> <com.apple.AuthKit/1 (com.apple.akd/1.0)>".into(),
            user_agent: "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0".into(),
        })))
}

async fn login() -> Result<(), Report> {
    println!("Use the same Apple ID that installed Ringfolio. Your password is not saved.");
    let email = ask("Apple ID:").to_lowercase();
    let password = rpassword::prompt_password("Password (hidden): ")?;
    let code = async |p: TwoFactorCallbackParams| {
        if let Some(e) = &p.last_error {
            println!("{e}");
        }
        for n in &p.numbers {
            println!("  p{} = text a code to {}", n.id, n.number_with_dial_code);
        }
        let answer = ask("Verification code (d = send to my devices, r = resend):");
        Ok(match answer.as_str() {
            "" => TwoFactorCallbackResponse::Abort,
            "d" => TwoFactorCallbackResponse::SendToDevices,
            "r" => TwoFactorCallbackResponse::ResendCode,
            a if a.starts_with('p') && a[1..].parse::<u32>().is_ok() => {
                TwoFactorCallbackResponse::SendSms(a[1..].parse().unwrap_or(0))
            }
            a => TwoFactorCallbackResponse::SubmitCode(a.to_string()),
        })
    };
    let mut account = AppleAccount::builder(&email).anisette_provider(anisette()?).login(&password, code).await?;
    let session = DeveloperSession::from_account(&mut account).await?;
    let s = store();
    s.store("adsid", &session.adsid)?;
    s.store("token", &serde_json::to_string(&session.token)?)?;
    s.store("apple_id", &email)?;
    println!("Signed in. {}", rules::login_note(session.token.expiry, now()));
    Ok(())
}

fn saved_token() -> Option<AppToken> {
    store().retrieve("token").ok().flatten().and_then(|t| serde_json::from_str(&t).ok())
}

async fn session() -> Result<(DeveloperSession, String), Report> {
    let s = store();
    let (Some(adsid), Some(token), Some(email)) = (s.retrieve("adsid")?, saved_token(), s.retrieve("apple_id")?) else {
        bail!("Not signed in. Run: ringfolio-resign login");
    };
    if rules::seconds(token.expiry) <= now() {
        bail!("The Apple sign-in has expired. Run: ringfolio-resign login");
    }
    let generator = AnisetteDataGenerator::new(Arc::new(RwLock::new(anisette()?)));
    let client = GrandSlam::new(generator.get_client_info().await?, false, None).await?;
    Ok((DeveloperSession::new(token, adsid, Arc::new(client), generator), email))
}

type Signer = Sideloader<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>;

async fn signer(interactive: bool) -> Result<Signer, Report> {
    let (session, email) = session().await?;
    let choose: MaxCertsCallbackBox = Box::new(|certs: Vec<DevelopmentCertificate>| {
        Box::pin(async move {
            println!("\nApple allows no more signing certificates on this account.");
            println!("Replacing one stops apps signed with it until they are installed again:");
            for (i, c) in certs.iter().enumerate() {
                println!("  {}: made by {}", i + 1, c.machine_name.as_deref().unwrap_or("unknown"));
            }
            let pick = ask("Number to replace, or Enter to cancel:").parse::<usize>().ok();
            Ok(pick
                .and_then(|n| certs.get(n.wrapping_sub(1)))
                .and_then(|c| c.serial_number.clone())
                .map(|serial| vec![serial]))
        })
    });
    Ok(SideloaderBuilder::new(session, email)
        .team_selection(TeamSelection::First)
        // Unattended runs never revoke anything.
        .max_certs_behavior(if interactive { MaxCertsBehavior::Prompt(choose) } else { MaxCertsBehavior::Error })
        .extensions_behavior(ExtensionsBehaviorSelection::Fixed(ExtensionsBehavior::ReuseMain))
        .storage(Box::new(store()))
        .machine_name(SERVICE.to_string())
        .build())
}

// ── phone ──

async fn phones() -> Result<Vec<UsbmuxdDevice>, Report> {
    Ok(UsbmuxdConnection::default().await?.get_devices().await?)
}

/// The phone chosen during setup, over USB if possible and Wi-Fi otherwise.
async fn phone(udid: &str) -> Result<Option<UsbmuxdDevice>, Report> {
    let mut found: Vec<_> = phones().await?.into_iter().filter(|d| d.udid == udid).collect();
    found.sort_by_key(|d| d.connection_type != Connection::Usb);
    Ok(found.into_iter().next())
}

async fn installed(device: &UsbmuxdDevice, bundle: &str) -> Result<Option<Installed>, Report> {
    let provider = device.to_provider(UsbmuxdAddr::from_env_var()?, SERVICE);
    let mut proxy = InstallationProxyClient::connect(&provider).await?;
    let apps = proxy.get_apps(Some("User"), None).await?;
    Ok(apps.iter().find(|(id, _)| rules::same_app(id, bundle)).map(|(id, info)| Installed {
        bundle: id.clone(),
        build: info
            .as_dictionary()
            .and_then(|d| d.get("CFBundleVersion"))
            .and_then(|v| v.as_string())
            .and_then(|v| v.parse().ok()),
    }))
}

// ── package ──

fn info_plist(app: &Path) -> Result<plist::Dictionary, Report> {
    Ok(plist::from_file(app.join("Info.plist"))?)
}

/// Build number and app ID of a package, without unpacking the rest of it.
fn read_package(ipa: &Path) -> Result<(u64, String), Report> {
    let out = Command::new("/usr/bin/unzip").arg("-p").arg(ipa).arg("Payload/*.app/Info.plist").output()?;
    let info: plist::Dictionary = plist::from_bytes(&out.stdout).context("That file is not a Ringfolio package")?;
    let text = |k: &str| info.get(k).and_then(|v| v.as_string()).unwrap_or_default().to_string();
    Ok((text("CFBundleVersion").parse().unwrap_or(0), text("CFBundleIdentifier")))
}

/// What the finished app really carries: both the signature and Apple's profile must agree.
fn inspect(app: &Path) -> Result<Signed, Report> {
    let info = info_plist(app)?;
    let text = |k: &str| info.get(k).and_then(|v| v.as_string()).unwrap_or_default().to_string();
    let verified = Command::new("/usr/bin/codesign").args(["--verify", "--strict"]).arg(app).output()?.status.success();
    let shown = Command::new("/usr/bin/codesign").args(["-d", "--entitlements", "-", "--xml"]).arg(app).output()?;
    let signature: plist::Dictionary = plist::from_bytes(&shown.stdout).unwrap_or_default();
    let profile = rules::profile(&fs::read(app.join("embedded.mobileprovision"))?)
        .ok_or_else(|| report!("The signed app has no readable profile"))?;
    let health = |d: &plist::Dictionary| {
        d.get("com.apple.developer.healthkit").and_then(|v| v.as_boolean()).unwrap_or(false)
    };
    Ok(Signed {
        bundle: text("CFBundleIdentifier"),
        build: text("CFBundleVersion").parse().unwrap_or(0),
        verified,
        health: health(&signature) && health(&profile.entitlements),
        expires: profile.expires,
    })
}

// ── commands ──

fn use_package(path: &Path) -> Result<(), Report> {
    let (build, bundle) = read_package(path)?;
    let mut state = load_state();
    if build < state.build.unwrap_or(0) {
        bail!("Build {build} is older than build {} already in use.", state.build.unwrap_or(0));
    }
    let part = home().join("Ringfolio.ipa.part");
    fs::copy(path, &part)?;
    fs::rename(part, package())?;
    state.build = Some(build);
    state.package_id = Some(bundle);
    state.changed = true;
    save_state(&state)?;
    println!("Build {build} will be used from now on.");
    Ok(())
}

async fn setup(path: &Path) -> Result<(), Report> {
    use_package(path)?;
    let mut state = load_state();
    let usb: Vec<_> = phones().await?.into_iter().filter(|d| d.connection_type == Connection::Usb).collect();
    match usb.as_slice() {
        [one] => state.udid = Some(one.udid.clone()),
        [] => bail!("Connect the iPhone by USB, unlock it and try again."),
        _ => bail!("Connect only the iPhone that has Ringfolio."),
    }
    save_state(&state)?;
    println!("iPhone remembered.");
    Ok(())
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    /// Scheduled: quiet unless something is wrong.
    Scheduled,
    /// Started by a person: does it now and may ask questions.
    Now,
    /// Sign and check, but leave the phone alone.
    Check,
}

async fn run(mode: Mode) -> Result<(), Report> {
    let mut state = load_state();
    if mode == Mode::Scheduled && !rules::due(&state, now()) {
        return Ok(());
    }
    let (Some(udid), Some(package_id)) = (state.udid.clone(), state.package_id.clone()) else {
        bail!("Not set up. Run: ringfolio-resign setup <Ringfolio.ipa>");
    };
    let Some(device) = phone(&udid).await? else {
        if mode == Mode::Scheduled {
            if rules::urgent(&state, now()) {
                bail!("Ringfolio expires soon and this Mac can't reach the iPhone. Connect it by USB.");
            }
            return Ok(());
        }
        bail!("The iPhone isn't reachable. Connect it by USB and unlock it.");
    };
    let current = installed(&device, &package_id).await?;
    let provider = device.to_provider(UsbmuxdAddr::from_env_var()?, SERVICE);

    let interactive = mode != Mode::Scheduled && std::io::stdin().is_terminal();
    let mut signer = signer(interactive).await?;
    let info = IdeviceInfo::from_device(&provider).await?;
    let team = signer.get_team().await?;
    signer.get_dev_session().ensure_device_registered(&team, &info.name, &info.udid, None).await?;
    println!("Signing build {}…", state.build.unwrap_or(0));
    let (app, _) = signer
        .sign_app(package(), Some(team), None::<fn(f32) -> std::future::Ready<()>>, None, Some(&info.udid))
        .await?;

    let result = async {
        let signed = inspect(&app)?;
        rules::check(&signed, current.as_ref(), now()).map_err(|e| report!("{e}"))?;
        println!("Checked: Apple Health kept, same app, valid {}.", rules::until(signed.expires, now()));
        if mode == Mode::Check {
            println!("The iPhone was not changed.");
            return Ok(None);
        }
        println!("Installing over the current app…");
        isideload::sideload::install::install_app(&provider, &app, |_| {}).await?;
        let after = installed(&device, &package_id).await?;
        if after.as_ref().map(|a| (&a.bundle, a.build)) != Some((&signed.bundle, Some(signed.build))) {
            bail!("The iPhone does not report the new version. Open Ringfolio and check Signing.");
        }
        Ok::<_, Report>(Some(signed))
    }
    .await;
    // The signed copy holds nothing private, but there is no reason to keep it.
    fs::remove_dir_all(&app).ok();

    if let Some(signed) = result? {
        state.expires = Some(signed.expires);
        state.last_success = Some(now());
        state.last_scheduled = if mode == Mode::Scheduled { Some(now()) } else { state.last_scheduled };
        state.changed = false;
        state.failures = 0;
        save_state(&state)?;
        println!("Done. Valid {}.", rules::until(signed.expires, now()));
    }
    Ok(())
}

fn status() {
    let s = load_state();
    println!("Build in use:      {}", s.build.map_or("none".into(), |b| b.to_string()));
    println!("iPhone remembered: {}", if s.udid.is_some() { "yes" } else { "no" });
    println!("App valid:         {}", s.expires.map_or("unknown".into(), |e| rules::until(e, now())));
    println!("Last re-sign:      {}", s.last_success.map_or("never".into(), |t| rules::ago(t, now())));
    println!("Last unattended:   {}", s.last_scheduled.map_or("never".into(), |t| rules::ago(t, now())));
    println!("Failures in a row: {}", s.failures);
    println!("Apple sign-in:     {}", saved_token().map_or("none".into(), |t| rules::login_note(t.expiry, now())));
}

// ── schedule ──

fn agent_file() -> PathBuf {
    PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(format!("Library/LaunchAgents/{AGENT}.plist"))
}
fn launchctl(args: &[&str]) -> bool {
    Command::new("/bin/launchctl").args(args).output().is_ok_and(|o| o.status.success())
}
fn domain() -> String {
    let id = Command::new("/usr/bin/id").arg("-u").output().map(|o| o.stdout).unwrap_or_default();
    format!("gui/{}", String::from_utf8_lossy(&id).trim())
}
fn schedule(on: bool) -> Result<(), Report> {
    launchctl(&["bootout", &format!("{}/{AGENT}", domain())]);
    if !on {
        fs::remove_file(agent_file()).ok();
        println!("Automatic re-signing is off.");
        return Ok(());
    }
    let log = home().join("log.txt").to_string_lossy().to_string();
    let job = plist::Value::Dictionary(plist::Dictionary::from_iter([
        ("Label", plist::Value::from(AGENT)),
        // Keeps an idle Mac from falling asleep halfway through signing.
        ("ProgramArguments", plist::Value::Array(vec![
            "/usr/bin/caffeinate".into(),
            "-i".into(),
            std::env::current_exe()?.to_string_lossy().to_string().into(),
            "scheduled".into(),
        ])),
        // Checks often and cheaply; it only signs when the app is due.
        ("StartInterval", plist::Value::from(3 * 3600)),
        ("RunAtLoad", true.into()),
        ("ProcessType", "Background".into()),
        ("StandardOutPath", log.clone().into()),
        ("StandardErrorPath", log.into()),
    ]));
    fs::create_dir_all(agent_file().parent().expect("has a parent"))?;
    job.to_file_xml(agent_file())?;
    if !launchctl(&["bootstrap", &domain(), &agent_file().to_string_lossy()]) {
        bail!("macOS did not accept the schedule.");
    }
    println!("Automatic re-signing is on. This Mac checks every 3 hours while it is awake.");
    Ok(())
}

const HELP: &str = "ringfolio-resign: keeps a free-signed Ringfolio from expiring

  login          sign in with the Apple ID that installed Ringfolio
  setup <ipa>    remember this package and the iPhone connected by USB
  use <ipa>      switch to a newer package
  check          sign and check, without touching the iPhone
  now            sign and install now
  on | off       turn the automatic schedule on or off
  status         show what it knows
  logout         forget the Apple sign-in";

#[tokio::main]
async fn main() {
    rustls::crypto::ring::default_provider().install_default().ok();
    isideload::init().ok();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    let work = async {
        match args.as_slice() {
            ["login"] => login().await,
            ["setup", ipa] => setup(Path::new(ipa)).await,
            ["use", ipa] => use_package(Path::new(ipa)),
            ["check"] => run(Mode::Check).await,
            ["now"] => run(Mode::Now).await,
            ["scheduled"] => match tokio::time::timeout(LIMIT, run(Mode::Scheduled)).await {
                Ok(r) => r,
                Err(_) => Err(report!("Re-signing took too long and was stopped.").into()),
            },
            ["on"] => schedule(true),
            ["off"] => schedule(false),
            ["status"] => {
                status();
                Ok(())
            }
            ["logout"] => {
                for key in ["adsid", "token", "apple_id"] {
                    store().delete(key)?;
                }
                println!("Signed out.");
                Ok(())
            }
            _ => {
                println!("{HELP}");
                Ok(())
            }
        }
    };
    if let Err(e) = work.await {
        let text = e.to_string();
        eprintln!("{} {text}", now());
        if args == ["scheduled"] {
            let mut s = load_state();
            s.failures += 1;
            save_state(&s).ok();
            if rules::worth_telling(&s, now()) {
                notify("Automatic re-signing needs attention. Run “ringfolio-resign status” or connect your iPhone.");
            }
        }
        std::process::exit(1);
    }
}
