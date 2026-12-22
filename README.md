# Computer Use Voice Remote

An open-source voice remote for **OpenAI’s Skydive on Mac**. Press either AirPods stem to start listening, then press again to stop listening and cancel the current task.

Developed independently by LeesLab. This project is not affiliated with, sponsored by, or endorsed by OpenAI or Apple. The current integration targets Skydive only.

[**Download Airo for Mac**](https://github.com/erossx/computer-use-voice-remote/releases/download/v1.2.2-build36/Airo-1.2.2-build36-macOS.dmg) · [**Download Airo for iPhone**](https://apps.apple.com/app/id6848177883) · [All releases](https://github.com/erossx/computer-use-voice-remote/releases) · [Support](SUPPORT.md) · [Privacy](PRIVACY.md)

## Key features

- **Automatic microphone switching.** Tap the microphone on iPhone, pinch it on Vision Pro, or press either AirPods stem with the Mac remote enabled. Airo switches to that microphone without a trip to Mac settings. Only one microphone streams at a time.
- **When to speak.** On iPhone and Vision Pro, wait for **Listening** before speaking. The Mac checks that audio capture stays active for four seconds before opening the remote microphone.
- **Auto-stop after silence.** Choose **10, 20, or 30 seconds**. If Airo detects no speech for that long, it turns off the microphone and asks Skydive to stop the current task.
- **Synced timer.** Change the silence timeout on your Mac, iPhone, or Vision Pro. The most recent selection applies across connected devices.

## 주요 기능

- **마이크 자동 전환** · iPhone에서 마이크를 탭하거나 Vision Pro에서 마이크를 핀치하세요. Mac에 연결된 AirPods은 리모컨을 켠 상태에서 스템을 한 번 누르세요. Mac에서 입력을 바꿀 필요 없이 마지막으로 켠 마이크 하나만 음성을 전송합니다.
- **말하기 시작** · iPhone과 Vision Pro에서는 **듣는 중**이 표시되면 말씀하세요. Mac에서 오디오 입력이 4초간 안정적으로 유지되는지 확인한 뒤 원격 마이크를 켭니다.
- **무음 자동 중단** · **10초, 20초, 30초** 중 선택한 시간 동안 말소리가 감지되지 않으면 Airo가 마이크를 끄고 Skydive에 진행 중인 작업의 중단을 요청합니다.
- **무음 시간 동기화** · Mac, iPhone, Vision Pro 중 어느 기기에서든 마지막으로 선택한 시간이 연결된 모든 기기에 적용됩니다.

[한국어 설치 및 사용 안내](#한국어-안내)

## Choose your device

| Device | How to get it |
| --- | --- |
| Mac | Open the notarized DMG and drag **Airo** to Applications. Includes Airo Mic. |
| iPhone | [Get Airo free on the App Store](https://apps.apple.com/app/id6848177883) · [iPhone source](Phone) · Requires Airo for Mac and iOS 17 or later. |

You can use the Mac app on its own. The optional iPhone companion is called **Airo**. All three apps, the virtual microphone and the shared protocol are available under the [MIT license](LICENSE). [Contribute improvements](CONTRIBUTING.md).

## Apple Vision Pro

The [native visionOS app](Vision) requires visionOS 2.4 or later. It is available here as source for developers. Use Mac build 36 with Airo Mic driver 5. When listening ends or the link drops, Airo restores the previous input when safe and leaves both Mac output devices unchanged. Quit older copies, replace Airo in Applications and approve the microphone update if prompted.

1. On the Mac, open Skydive and Airo. Under Manage paired devices, select **Vision Pro** and copy the pairing code.
2. On the same trusted network, paste the code in Airo on Vision Pro. Compare the digits and approve on Vision Pro first, then Mac.
3. Place the small window beside Mac Virtual Display. Look at the microphone and pinch once. Wait for the listening indicator. Pinch again to stop. The ellipsis menu includes push-to-talk and the option to stop the current task.

Build with the visionOS SDK after generating the project. Choose your own signing team and bundle ID for device deployment.

```sh
xcodebuild -scheme AiroVision -configuration Release -destination 'generic/platform=visionOS' CODE_SIGNING_ALLOWED=NO build
```

## Get started

1. Use macOS 26 or later. Confirm you can [use Skydive on your Mac](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac). Account and regional availability may vary.
2. Open Airo on your Mac. Where available, grant control access only to Skydive. On macOS versions before 27.3, Accessibility permission grants broader system access. Only grant this permission to a trusted build. The integration depends on Skydive’s macOS menu commands, which may change.
3. Install the bundled virtual microphone from the app. macOS requests administrator approval to install the signed audio driver. Restart your Mac if the microphone is not detected.
4. Choose AirPods as your Mac’s audio output, enable the AirPods remote and allow microphone access. Wait a second after the ready tone. Press a stem once and wait for the listening indicator before speaking.
5. Press again to stop. If the headset control is unavailable, use the stop button in the Mac app. A mute banner or Siri may briefly appear depending on your AirPods settings. Other media controls may trigger listening while armed. Turn the remote off when finished.

For iPhone control, put both devices on the same trusted network. Scan the Mac QR code, compare the numbers, then approve on iPhone and Mac. Never share these codes. On later connections, the phone reconnects automatically. Keep the iPhone app in the foreground. Locking the screen ends transmission.

## Privacy and removal

The bridge temporarily changes the default input and streams audio locally to Skydive. Skydive processes requests under its own service terms. Avoid concurrent recording apps. The Mac app checks audio clients and watches for Bluetooth hang-up events during direct use. These checks cannot guarantee exclusive microphone access. Pairing credentials are stored in Keychain. Revoke the pairing on the Mac before transferring a device. Forgetting a Mac on the iPhone only clears that phone’s credentials. Also remove the saved pairing on the iPhone.

When a session ends, Airo restores the previous input or falls back to the built-in microphone if the previous device is unavailable. If Airo quits unexpectedly and the virtual microphone remains selected, reopen Airo when no apps are recording, or choose your microphone in System Settings → Sound → Input.

Deleting the app leaves the system driver installed. Quit audio apps, remove only `/Library/Audio/Plug-Ins/HAL/SkydiveRemoteMic.driver` in Finder and restart macOS. Check your input in System Settings.

## Build and test

Use Xcode 27.3 or newer for full per-app control on macOS 27.3 and install XcodeGen. From the repository root, run the following for a local compile check.

```sh
xcodegen generate
xcodebuild -scheme VoiceBridge -configuration Debug -destination 'platform=macOS' CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
bash Driver/Tests/run.sh
zsh Tests/Privacy.sh
```

A local ad hoc build is for development. The installer only accepts drivers signed by the expected publisher. Contributors can run the [driver host tests](Driver/README.md) without installing a driver. Distribution requires Developer ID signing, a secure timestamp and Apple notarization. Do not disable macOS protections.

### iPhone

The iPhone app runs on iOS 17 or later. To build without signing after generating the project, run the following command.

```sh
xcodebuild -scheme VoiceRemote -configuration Release -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

For on-device testing use your own team and bundle identifier. See the [contributor guide](CONTRIBUTING.md#building-iphone-contributions). Access to Skydive is separate from Airo.

## 한국어 안내

Computer Use Voice Remote는 Mac에서 OpenAI의 Skydive를 AirPods, iPhone 또는 Apple Vision Pro로 제어하는 독립 앱입니다. OpenAI 또는 Apple과 제휴 관계가 없습니다.

- **Mac** · [공증된 Airo 다운로드](https://github.com/erossx/computer-use-voice-remote/releases/download/v1.2.2-build36/Airo-1.2.2-build36-macOS.dmg) 후 응용 프로그램 폴더로 옮겨 실행하세요. AirPods을 Mac에 연결하면 iPhone 없이도 사용할 수 있습니다.
- **iPhone** · [App Store에서 Airo 무료 다운로드](https://apps.apple.com/app/id6848177883) · iOS 17 이상과 Mac용 Airo가 필요합니다. [iPhone 소스 코드](Phone)도 MIT 라이선스로 공개합니다.
- 마이크를 설치한 뒤 제어할 앱으로 Skydive만 선택하세요. AirPods 리모컨을 켜고 준비음이 끝나면 스템을 짧게 한 번 누르세요. 다시 누르면 듣기와 진행 중인 작업이 중단됩니다.
- **Vision Pro** · [visionOS 2.4 이상용 소스](Vision)를 공개합니다.  Mac 빌드 36와 Airo Mic 드라이버 5를 사용하세요. Mac의 기기 등록 관리에서 Vision Pro를 선택한 뒤 연결 코드를 복사하세요. 같은 네트워크에서 Vision Pro의 Airo에 붙여넣고 숫자가 일치할 때만 Vision Pro와 Mac 순서로 승인하세요.
- Mac 가상 디스플레이 옆에 버튼을 놓고 마이크를 바라보며 한 번 핀치하세요. ‘듣는 중’이 표시되면 말하고 다시 핀치해 종료하세요. 더보기에서 누르고 말하기와 작업 중단 여부를 설정할 수 있습니다. iPhone과 Vision Pro 등록은 별도로 유지됩니다.
- iPhone을 사용할 때는 처음 한 번만 QR 코드를 스캔하세요. 양쪽 숫자가 같을 때만 iPhone과 Mac 순서로 승인하세요. 화면을 잠그면 음성 전송이 종료됩니다.

## License

The source code is available under the [MIT License](LICENSE). Third-party product names belong to their respective owners. This project does not distribute Skydive or provide access to OpenAI services.

## Security checks

Run the checks below on a Mac. Both network tests use synthetic peers over the loopback interface. They do not require inbound access from the LAN, an iPhone or a microphone. Never enable the `WIRE_TEST` compilation condition in an app build.

```sh
mkdir -p .build
swiftc -swift-version 5 Shared/Wire.swift Tests/SecureChannelTest.swift -o .build/secure
.build/secure
swiftc -D WIRE_TEST -swift-version 5 Shared/Wire.swift Tests/WireGuardTest.swift -o .build/wirecheck
.build/wirecheck
zsh Tests/Pairing.sh
```

For a suspected security issue, use [private vulnerability reporting](https://github.com/erossx/computer-use-voice-remote/security/advisories/new). Omit pairing codes, credentials and recordings.
