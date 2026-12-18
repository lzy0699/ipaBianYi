# BlobSaver (iOS 15+)

根据设备型号 + ECID（可选 generator / ApNonce）向 Apple TSS 服务器请求并保存 `.shsh2`，参考 airsquared/blobsaver。

## 构建
方式 A（XcodeGen）：
    brew install xcodegen
    xcodegen generate && open BlobSaver.xcodeproj

方式 B：Xcode 新建 iOS App（SwiftUI，最低 iOS 15.0），把 BlobSaver/ 下的 .swift 文件拖入，
并在 Info 中添加：
- UIFileSharingEnabled = YES
- LSSupportsOpeningDocumentsInPlace = YES
- App Transport Security Settings → Allow Arbitrary Loads = YES（仅用于 http 回退，可去掉）

## 说明
- 保存位置：Documents/Blobs，文件名 `ECID_设备_板型_版本-Build[_apnonce].shsh2`
- 不请求基带 ticket（无需 BbSNUM 等）
- 只保存 api.ipsw.me 标记为仍在签名的正式版固件

## 无 Mac 编译 IPA（GitHub Actions）
1. 新建 GitHub 仓库，把本目录全部内容（含 .github 文件夹）推送上去
2. 打开仓库 Actions → Build IPA → 等待完成
3. 在运行结果底部 Artifacts 下载 BlobSaver-ipa，解压得到未签名的 BlobSaver.ipa
4. 用 Sideloadly / AltStore / TrollStore 等安装（会用你的 Apple ID 重新签名）

## 有 Mac 时
    xcodegen generate
    xcodebuild -project BlobSaver.xcodeproj -scheme BlobSaver -sdk iphoneos -configuration Release \
      -derivedDataPath build CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build
    mkdir Payload && cp -R build/Build/Products/Release-iphoneos/BlobSaver.app Payload/ && zip -r BlobSaver.ipa Payload
