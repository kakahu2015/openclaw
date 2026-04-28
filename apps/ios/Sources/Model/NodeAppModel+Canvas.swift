import Foundation

extension NodeAppModel {
    func showA2UIOnConnectIfNeeded() async {
        await MainActor.run {
            self.screen.showDefaultCanvas()
        }
    }

    func showLocalCanvasOnDisconnect() {
        self.screen.showDefaultCanvas()
    }
}
