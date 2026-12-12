# Ovis for iPhone, the light way

A small Objective-C app that shows Ovis's own web UI from your PC and transcribes dictation **on the phone**:
Typhoon for Thai, Parakeet for English, Apple's recognizer for the rest. It builds on Linux, with no Mac or
Xcode, and installs unsigned through [LiveContainer](https://github.com/LiveContainer/LiveContainer).

- **SSH, not pairing.** `tunnel.c` (libssh2) forwards the phone's `127.0.0.1:7317` to the PC's `127.0.0.1:7317`.
  Ovis serves its own machine without pairing, so the page loads as it would in a browser on the PC: no relay,
  account, QR code or certificate. The PC lets the phone in with an SSH key, which can be declared like any other.
- **Speech models.** `typhoon-speech.js` replaces the page's `webkitSpeechRecognition`. `models.json` lists the
  models: `sherpa` ones run on the phone (sherpa-onnx), `webkit` hands over to Apple's. Auto picks one from Ovis's
  Dictation language; holding the mic opens a menu to choose.

## Build

```sh
nix shell nixpkgs#llvmPackages_21.clang-unwrapped nixpkgs#llvm nixpkgs#perl nixpkgs#gnumake nixpkgs#jq nixpkgs#curl -c ./deps.sh
nix shell nixpkgs#llvmPackages_21.clang-unwrapped nixpkgs#llvmPackages_21.lld nixpkgs#llvm nixpkgs#ldid nixpkgs#zip nixpkgs#jq -c ./build.sh
```

`deps.sh` downloads about 1 GB into `~/.cache/ovis-ios` (`OVIS_IOS_DEPS` overrides it), each file pinned by
sha256: the theos iOS 16.5 SDK, sherpa-onnx and onnxruntime for iOS, OpenSSL and libssh2 (cross-built), and the
models. `build.sh` writes `out/Ovis.ipa`, about 560 MB because the models ship inside.

## Set up

1. On the PC, run Ovis (it listens on `127.0.0.1:7317`) and sshd.
2. Install `Ovis.ipa` in LiveContainer and open it. Enter your SSH login, such as `you@192.168.1.20`.
3. Compare the host key it shows with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` on the PC, then trust it.
4. It then shows this iPhone's public key, made on first use and kept in the Keychain. Add it to the PC's
   authorized keys, limited to the tunnel:

   ```
   restrict,port-forwarding,permitopen="127.0.0.1:7317",command="/bin/false" ssh-ed25519 AAAA... ovis-iphone
   ```

   On NixOS: `users.users.<you>.openssh.authorizedKeys.keys = [ ''restrict,...'' ];`, with
   `${pkgs.coreutils}/bin/false` as the command.
5. Tap **Retry**. A three-finger hold opens the menu again: speech model, SSH target, and this iPhone's key.

## Add a model

Add an entry to `models.json`: `engine` `sherpa`, `family` `transducer`, `nemo_transducer` or `whisper` (each is
one case in `makeRecognizer` in `main.m`), its `files`, and the Hugging Face `hf` repo, `revision` and `sha256` of
each file for `deps.sh`. `langs` and `menu` decide when Auto uses it and how the menu lists it.

## Test the tunnel on Linux

`tunnel-test.c` runs `tunnel.c` against any sshd. It prints its key (from `seed`, made if missing), logs its events
and trusts the first host key; authorize that key on the sshd, then:

```sh
gcc -I. tunnel-test.c tunnel.c -lssh2 -lcrypto -lpthread -o tunnel-test   # with libssh2 and OpenSSL headers
./tunnel-test seed 127.0.0.1 22 you 17317 7317 &
curl http://127.0.0.1:17317/
```

`kill -USR1` shuts its listening socket, as iOS may while the app is suspended, to check that it binds again.

## Limits

- While the tunnel is up, another app on the phone could open `127.0.0.1:7317` and get the same access.
- The bundle ID, Keychain service and saved-choice key keep the app's first name (`typhoon`, `ovis-th`), so an
  installed copy keeps its key and choices across updates.
- No push alerts, relay or interim results: those are the official app's.
