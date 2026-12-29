import UIKit

extension UIViewController {
    /// Consistent presentation for account details and certificate/profile pickers.
    func presentSettingsSheet(from presentingViewController: UIViewController, expanded: Bool = false) {
        let nav = UINavigationController(rootViewController: self)
        #if !os(tvOS)
        nav.modalPresentationStyle = .pageSheet
        if let sheet = nav.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            if expanded { sheet.selectedDetentIdentifier = .large }
            sheet.prefersGrabberVisible = true
        }
        #else
        nav.modalPresentationStyle = .fullScreen
        #endif
        presentingViewController.present(nav, animated: true)
    }
}
