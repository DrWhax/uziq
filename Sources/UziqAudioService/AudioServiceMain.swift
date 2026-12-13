import Foundation

@main
enum AudioServiceMain {
    static func main() {
        let delegate = AudioServiceDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
        // `resume()` on the service listener does not return.
    }
}
