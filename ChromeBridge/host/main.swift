// Standalone native-messaging host for the SpaceLaunch Bridge Chrome extension.
// Built by ChromeBridge/install.sh together with Sources/SpaceLaunch/Core/NativeHost.swift.
// Chrome starts it with the extension origin as argv[1] and talks over stdin/stdout; it relays
// every frame to the running SpaceLaunch app over ~/Library/Application Support/SpaceLaunch/bridge.sock.
NativeHost.main()
