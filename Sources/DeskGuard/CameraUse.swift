import AVFoundation
import CoreMediaIO

/// Whether some process is capturing from a camera. Reading this never opens the camera.
/// `AVCaptureDevice.isInUseByAnotherApplication` stayed false in tests with a second process
/// capturing (see `--sharetest`), so this asks CoreMediaIO instead.
enum CameraUse {
    /// True while any process, DeskGuard included, is capturing from the camera.
    static func isRunningSomewhere(_ uniqueID: String) -> Bool {
        guard let id = objectID(uniqueID) else { return false }
        var running: UInt32 = 0
        var used: UInt32 = 0
        var a = address(kCMIODevicePropertyDeviceIsRunningSomewhere)
        let err = CMIOObjectGetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &used, &running)
        return err == 0 && running != 0
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func objectID(_ uniqueID: String) -> CMIOObjectID? {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var a = address(kCMIOHardwarePropertyDevices)
        var size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &a, 0, nil, &size) == 0, size > 0 else { return nil }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(system, &a, 0, nil, size, &used, &ids) == 0 else { return nil }
        return ids.first { id in
            var uid: Unmanaged<CFString>?
            var u = address(kCMIODevicePropertyDeviceUID)
            let err = CMIOObjectGetPropertyData(id, &u, 0, nil, UInt32(MemoryLayout<Unmanaged<CFString>?>.size), &used, &uid)
            return err == 0 && uid?.takeRetainedValue() as String? == uniqueID
        }
    }
}
