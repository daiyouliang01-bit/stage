import Foundation

enum SystemDockReaderTests {
  static func run() {
    test("解析系统 Dock plist：URL 解码、去重、过滤 MacStage 与 Apps.app") {
      let payload: [String: Any] = [
        "persistent-apps": [
          [
            "tile-data": [
              "file-label": "App",
              "bundle-identifier": "com.apple.apps.launcher",
              "file-data": ["_CFURLString": "file:///System/Applications/Apps.app/"],
            ]
          ],
          [
            "tile-data": [
              "file-label": "MacStage",
              "bundle-identifier": "local.macstage.desktop",
              "file-data": ["_CFURLString": "file:///Applications/MacStage.app/"],
            ]
          ],
          [
            "tile-data": [
              "file-label": "微信",
              "bundle-identifier": "com.tencent.xinWeChat",
              "file-data": ["_CFURLString": "file:///Applications/WeChat.app/"],
            ]
          ],
          [
            "tile-data": [
              "file-label": "App Store",
              "bundle-identifier": "com.apple.AppStore",
              "file-data": ["_CFURLString": "file:///System/Applications/App%20Store.app/"],
            ]
          ],
          [
            "tile-data": [
              "file-label": "微信重复",
              "bundle-identifier": "com.tencent.xinWeChat",
              "file-data": ["_CFURLString": "file:///Applications/WeChat.app/"],
            ]
          ],
          [
            "tile-data": [
              "file-label": "",
              "bundle-identifier": "",
              "file-data": ["_CFURLString": "file:///Applications/Antigravity.app/"],
            ]
          ],
        ]
      ]

      let data = try! PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
      let items = SystemDockReader.parsePersistentApps(from: data)
      check(items.count == 3, "应过滤并去重为 3 项，实际 \(items.count)")
      check(items[0].name == "微信" && items[0].appPath == "/Applications/WeChat.app", "第 1 项应为微信，且去掉尾部斜杠")
      check(items[1].name == "App Store" && items[1].appPath == "/System/Applications/App Store.app", "空格 URL 应正确解码")
      check(items[2].name == "Antigravity" && items[2].id == "/Applications/Antigravity.app", "缺 label/bundleId 时应回退文件名与路径")
    }
  }
}
