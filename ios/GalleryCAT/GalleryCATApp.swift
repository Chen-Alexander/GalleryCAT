// GalleryCATApp.swift
// 职责：SwiftUI App 入口 —— 创建全局 AppModel 并注入环境。

import SwiftUI

@main
struct GalleryCATApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
        }
    }
}
