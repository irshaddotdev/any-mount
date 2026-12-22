import AnyMountUI
import SwiftUI

struct AnyMountApp: App {
    @State private var model = {
        let model = DiskModel()
        model.start()
        return model
    }()

    var body: some Scene {
        MenuBarExtra("AnyMount", systemImage: "externaldrive.badge.plus") { PanelView(model: model) }
            .menuBarExtraStyle(.window)
    }
}

AnyMountApp.main()
