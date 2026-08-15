import AppKit

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    
    var statusItem: NSStatusItem!
    var volumeView: VolumeBarView!

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Cập nhật chiều dài statusItem thành 90
        statusItem = NSStatusBar.system.statusItem(withLength: 90)
                
        // Cập nhật width của view đồng bộ ở mức 90
        volumeView = VolumeBarView(frame: NSRect(x: 0, y: 0, width: 90, height: 36))
        
        // Cụm AutoLayout giữ nguyên
        if let button = statusItem.button {
            button.addSubview(volumeView)
            
            volumeView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                volumeView.leadingAnchor.constraint(equalTo: button.leadingAnchor),
                volumeView.trailingAnchor.constraint(equalTo: button.trailingAnchor),
                volumeView.topAnchor.constraint(equalTo: button.topAnchor, constant: 2),
                volumeView.bottomAnchor.constraint(equalTo: button.bottomAnchor, constant: -2)
            ])
        }
    }
}
