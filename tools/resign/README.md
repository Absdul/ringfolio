# ringfolio-resign

Renews a free-signed Ringfolio before its seven days run out, from a Mac, without anyone
doing anything. It uses [isideload](https://github.com/nab138/isideload) (MIT), the library
inside iloader, because that asks Apple for the HealthKit permission the app declares.

```sh
cargo build --release
ringfolio-resign login               # Apple ID and code, typed here only
ringfolio-resign setup Ringfolio.ipa # iPhone connected by USB
ringfolio-resign check               # signs and checks, leaves the phone alone
ringfolio-resign now                 # signs and installs
ringfolio-resign on                  # every 3 hours, renews when under 4 days are left
```

Before installing it checks that the signature is valid, HealthKit is in both the signature and
Apple's profile, the app ID is the one on the phone, and the phone does not have a newer build.
Unattended runs never revoke a certificate.

The password is not stored. The login session and signing key are in the Mac's Keychain. Like
iloader, it gets Apple's required device headers from `ani.iloader.app`, which does not receive
the Apple ID or password.
