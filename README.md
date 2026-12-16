# Computer Use Voice Remote

An open-source voice remote for **OpenAI’s Skydive on Mac**. Press either AirPods stem to start listening, then press again to stop listening and cancel the current task.

Developed independently by LeesLab. This project is not affiliated with, sponsored by, or endorsed by OpenAI or Apple. The current integration targets Skydive only.

## Choose your device

| Device | How to get it |
| --- | --- |
| Mac | This repository contains the open-source Mac app and its virtual microphone driver. See the build instructions below. |
| iPhone | Airo is planned for the Apple App Store. The app is not yet available for download. |

You can use the Mac app on its own. The optional iPhone companion is called **Airo**. This repository includes the shared protocol. The iPhone client is maintained separately.

## Get started

1. Use macOS 26 or later. Confirm you can [use Skydive on your Mac](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac). Account and regional availability may vary.
2. Open the Mac app (currently built as Nimvoca). Grant control access only to Skydive. The integration depends on Skydive’s macOS menu commands, which may change.
3. Install the bundled virtual microphone from the app. macOS requests administrator approval to install the signed audio driver. Restart your Mac if the microphone is not detected.
4. Choose AirPods as your Mac’s audio output, enable the AirPods remote and allow microphone access. Wait a second after the ready tone. Press a stem once and wait for the listening indicator before speaking.
5. Press again to stop. If the headset control is unavailable, use the stop button in the Mac app. A mute banner or Siri may briefly appear depending on your AirPods settings. Other media controls may trigger listening while armed. Turn the remote off when finished.

For iPhone control, disable the Mac AirPods remote and put both devices on the same trusted network. Scan the Mac QR code, compare the numbers, then approve on iPhone and Mac. Never share these codes. On later connections, the phone reconnects automatically. Keep the iPhone app in the foreground. Locking the screen ends transmission.

## Privacy and removal

The bridge temporarily changes the default input and streams audio locally to Skydive. Skydive processes requests under its own service terms. Avoid concurrent recording apps. The Mac app checks audio clients and watches for Bluetooth hang-up events during direct use. These checks cannot guarantee exclusive microphone access. Pairing credentials are stored in Keychain. Revoke the pairing on the Mac before transferring a device.

Deleting the app leaves the system driver installed. Quit audio apps, remove only `/Library/Audio/Plug-Ins/HAL/SkydiveRemoteMic.driver` in Finder and restart macOS. Check your input in System Settings.

## Build and test

Install Xcode and XcodeGen. From the repository root, run the following for a local compile check.

```sh
xcodegen generate
xcodebuild -scheme VoiceBridge -configuration Debug -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
bash Driver/Tests/run.sh
zsh Tests/Privacy.sh
```

A local ad hoc build is for development. The installer only accepts drivers signed by the expected publisher. Contributors can run the [driver host tests](Driver/README.md) without installing a driver. Distribution requires Developer ID signing, a secure timestamp and Apple notarization. Do not disable macOS protections.

## 한국어 안내

Computer Use Voice Remote는 Mac에서 OpenAI의 Skydive를 AirPods이나 iPhone으로 제어하는 독립 앱입니다. OpenAI 또는 Apple과 제휴 관계가 없습니다.

- **Mac**은 이 저장소에서 앱과 자체 가상 마이크의 소스 코드를 제공합니다. AirPods을 Mac에 연결하면 iPhone 없이도 사용할 수 있습니다.
- **iPhone** · Airo는 Apple App Store에 정식 출시할 예정입니다. 출시 후 이곳에 다운로드 링크를 안내합니다.
- 마이크를 설치한 뒤 제어할 앱으로 Skydive만 선택하세요. AirPods 리모컨을 켜고 준비음이 끝나면 스템을 짧게 한 번 누르세요. 다시 누르면 듣기와 진행 중인 작업이 중단됩니다.
- iPhone을 사용할 때는 Mac의 AirPods 리모컨을 끄고 처음 한 번만 QR 코드를 스캔하세요. 양쪽 숫자가 같을 때만 iPhone과 Mac 순서로 승인하세요. 화면을 잠그면 음성 전송이 종료됩니다.

## License

The source code is available under the [MIT License](LICENSE). Third-party product names belong to their respective owners. This project does not distribute Skydive or provide access to OpenAI services.
