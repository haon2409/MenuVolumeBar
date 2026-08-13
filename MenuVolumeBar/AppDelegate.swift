import AppKit

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    
    var statusItem: NSStatusItem!
    var volumeView: VolumeBarView!

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        // Khởi tạo Status Item trên thanh menu
        statusItem = NSStatusBar.system.statusItem(withLength: 100)
                
        // Tăng chiều cao từ 24 lên 32 hoặc 36 (tùy thuộc vào kích thước thực tế của bản gốc)
        volumeView = VolumeBarView(frame: NSRect(x: 0, y: 0, width: 140, height: 36))
        
        // Gắn view vào Status Item[cite: 6]
        if let button = statusItem.button {
            button.addSubview(volumeView)
            
            // Căn chỉnh constraint để view lấp đầy button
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
