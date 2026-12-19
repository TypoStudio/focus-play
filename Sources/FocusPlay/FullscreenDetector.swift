import AppKit
import IOKit.pwr_mgt

/// 디스플레이별로 두 신호를 수집한다(판정·디바운스는 호출 측에서 결합):
///  - fullscreenOwners: 화면을 메뉴바 영역까지 꽉 채운 일반 앱 윈도우의 owner 앱 이름
///  - videoFullscreensDirect: 그 전체화면 윈도우의 owner PID 자신이 영상 재생(디스플레이 sleep
///    방지) assertion 을 직접 보유하는 디스플레이. 일반 브라우저 탭·네이티브 플레이어가 여기 해당.
/// PWA 는 윈도우 프로세스(app_mode_loader)와 재생 assertion 프로세스(Chrome 본체)의 PID 가 달라
/// 이 직접 매칭에 잡히지 않는다(macOS 신호로 구별 불가) → 호출 측에서 수동(⌘D)으로 처리한다.
enum FullscreenDetector {

    private static let debugEnabled = ProcessInfo.processInfo.environment["FOCUSPLAY_DEBUG"] != nil
    nonisolated(unsafe) private static var lastDbg = ""
    private static func dbg(_ s: String) {
        guard debugEnabled, s != lastDbg else { return }
        lastDbg = s
        FileHandle.standardError.write(Data((s + "\n").utf8))
    }

    // 미션컨트롤·Dock·배경 등 시스템 UI 의 풀스크린 윈도우를 전체화면으로 오인하지 않도록 제외.
    private static let excludedOwners: Set<String> = ["Dock", "Window Server", "WindowServer", "Wallpaper"]

    struct Scan {
        var fullscreenOwners: [CGDirectDisplayID: String] = [:]    // 전체화면 윈도우의 owner 앱 이름
        var videoFullscreensDirect: Set<CGDirectDisplayID> = []    // 전체화면 윈도우의 owner PID 가 직접 재생 assertion 보유
    }

    static func scan() -> Scan {
        var scan = Scan()
        let playingPIDs = displaySleepBlockingPIDs()

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return scan
        }
        let fsSpaces = nativeFullscreenSpaces()

        for screen in NSScreen.screens {
            guard let displayID = screen.displayID else { continue }

            // 1) 네이티브 전체화면 Space: 메뉴바 '항상 보기' 설정이면 전체화면 창이 메뉴바 아래(y+30)에서
            //    시작해 아래 기하 판정에 안 걸린다 → Space 정보(소유 PID·창 번호)로 직접 판정한다.
            if let fs = fsSpaces[displayID] {
                let info = infoList.first { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == fs.windowID }
                let owner = info?[kCGWindowOwnerName as String] as? String
                    ?? NSRunningApplication(processIdentifier: fs.pid)?.localizedName ?? ""
                if !excludedOwners.contains(owner) {
                    scan.fullscreenOwners[displayID] = owner
                    if playingPIDs.contains(fs.pid) {
                        scan.videoFullscreensDirect.insert(displayID)
                    }
                    continue
                }
            }

            // 2) 기하 판정: 비네이티브 전체화면(창이 화면을 통째로 덮는 플레이어·게임), 전체화면 전환 애니메이션.
            let screenFrameTop = topLeftFrame(of: screen)   // CGWindow 좌표계(top-left origin)
            let topInset = screen.safeAreaInsets.top         // 노치/메뉴바 높이 (외장 0, 맥북 노치 32)

            for info in infoList {
                let layer = info[kCGWindowLayer as String] as? Int ?? 0
                if layer != 0 { continue }

                let owner = info[kCGWindowOwnerName as String] as? String ?? ""
                if excludedOwners.contains(owner) { continue }

                guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                    continue
                }

                if covers(screenFrameTop, with: bounds, topInset: topInset) {
                    scan.fullscreenOwners[displayID] = owner
                    let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
                    if playingPIDs.contains(ownerPID) {
                        scan.videoFullscreensDirect.insert(displayID)
                    }
                    break
                }
            }
        }

        dbg("playingPIDs=\(playingPIDs.sorted()) full=\(scan.fullscreenOwners.map { "d\($0.key):\($0.value)" }.sorted()) videoFSDirect=\(scan.videoFullscreensDirect.sorted())")
        return scan
    }

    // MARK: - 네이티브 전체화면 Space (CoreGraphics 비공개 API, dlsym 로 로드 → 없으면 기하 판정만 사용)

    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let cgsMainConnectionID: CGSMainConnectionIDFn? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSMainConnectionID")   // RTLD_DEFAULT
            .map { unsafeBitCast($0, to: CGSMainConnectionIDFn.self) }
    private static let cgsCopyManagedDisplaySpaces: CGSCopyManagedDisplaySpacesFn? =
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCopyManagedDisplaySpaces")
            .map { unsafeBitCast($0, to: CGSCopyManagedDisplaySpacesFn.self) }

    private static let fullscreenSpaceType = 4

    /// 현재 Space 가 네이티브 전체화면인 디스플레이 → (전체화면 앱 PID, 전체화면 창 번호).
    /// Split View(두 창 타일)는 fs_wid 가 없으므로 제외되고 기하 판정으로 넘어간다.
    private static func nativeFullscreenSpaces() -> [CGDirectDisplayID: (pid: pid_t, windowID: UInt32)] {
        guard let mainConn = cgsMainConnectionID, let copySpaces = cgsCopyManagedDisplaySpaces,
              let displays = copySpaces(mainConn())?.takeRetainedValue() as? [[String: Any]] else {
            return [:]
        }

        var uuidToID: [String: CGDirectDisplayID] = [:]
        for screen in NSScreen.screens {
            guard let id = screen.displayID,
                  let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let str = CFUUIDCreateString(nil, uuid) as String? else { continue }
            uuidToID[str.uppercased()] = id
        }

        var result: [CGDirectDisplayID: (pid: pid_t, windowID: UInt32)] = [:]
        for display in displays {
            guard let ident = display["Display Identifier"] as? String,
                  let current = display["Current Space"] as? [String: Any],
                  (current["type"] as? NSNumber)?.intValue == fullscreenSpaceType,
                  let pid = (current["pid"] as? NSNumber)?.int32Value,
                  let wid = (current["fs_wid"] as? NSNumber)?.uint32Value else { continue }
            // "Displays have separate Spaces" 꺼짐이면 식별자가 "Main".
            let displayID = ident == "Main" ? CGMainDisplayID() : uuidToID[ident.uppercased()]
            if let displayID { result[displayID] = (pid, wid) }
        }
        return result
    }

    /// 디스플레이가 꺼지지 않게 막는 assertion(= 영상 재생 신호)을 가진 프로세스 PID 집합.
    private static func displaySleepBlockingPIDs() -> Set<pid_t> {
        var pids = Set<pid_t>()

        var assertionsRef: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&assertionsRef) == kIOReturnSuccess,
              let byPID = assertionsRef?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else {
            return pids
        }

        for (pidNumber, assertions) in byPID {
            for assertion in assertions {
                let type = assertion[kIOPMAssertionTypeKey as String] as? String ?? ""
                // "...Display..." 류만(영상 재생 신호). 단 시스템(powerd)이 거는 Internal 류는 제외.
                if type.localizedCaseInsensitiveContains("display"),
                   !type.localizedCaseInsensitiveContains("internal") {
                    pids.insert(pid_t(truncating: pidNumber))
                    break
                }
            }
        }

        return pids
    }

    /// 윈도우가 모니터 전체 프레임을 사실상 덮는지 판정 (작은 오차 허용).
    /// 노치 디스플레이는 전체화면이어도 상단 메뉴바 영역(topInset)이 비므로 그만큼 추가 허용.
    /// 일반 최대화 창은 메뉴바 아래에서 시작하므로 originMatches 에서 걸러진다.
    private static func covers(_ screenFrame: CGRect, with window: CGRect, topInset: CGFloat) -> Bool {
        let tolerance: CGFloat = 2
        let topAllow = tolerance + topInset + 4

        let coversWidth = window.width >= screenFrame.width - tolerance
        let coversHeight = window.height >= screenFrame.height - topAllow
        let originMatches =
            abs(window.minX - screenFrame.minX) <= tolerance &&
            window.minY >= screenFrame.minY - tolerance &&
            window.minY <= screenFrame.minY + topAllow
        return coversWidth && coversHeight && originMatches
    }

    /// NSScreen.frame(bottom-left origin) 을 CGWindow 좌표계(top-left origin)로 변환.
    private static func topLeftFrame(of screen: NSScreen) -> CGRect {
        guard let primary = NSScreen.screens.first else { return screen.frame }
        let primaryTop = primary.frame.maxY
        let f = screen.frame
        let flippedY = primaryTop - f.maxY
        return CGRect(x: f.minX, y: flippedY, width: f.width, height: f.height)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }
}
