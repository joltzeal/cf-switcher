import AppKit
import SwiftUI

@main
struct CFSwitcherApp: App {
    @State private var viewModel = AppViewModel()

    init() {
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarPopoverView(viewModel: viewModel)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: viewModel.menuBarIconName)
                if let label = viewModel.menuBarTitle {
                    Text(label)
                        .font(.system(size: 12))
                }
            }
        }
        .menuBarExtraStyle(.window)
    }
}
