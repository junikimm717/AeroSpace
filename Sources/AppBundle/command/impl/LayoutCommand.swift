import AppKit
import Common

struct LayoutCommand: Command {
    let args: LayoutCmdArgs
    /*conforms*/ let shouldResetClosedWindowsCache = true

    func run(_ env: CmdEnv, _ io: CmdIo) async -> BinaryExitCode {
        if args.forNextDetectedWindow {
            if let it = args.toggleBetween.val.singleOrNil() {
                global_layoutForNextDetectedWindow = it
                return .succ
            } else {
                return .fail(io.err(bugPrompt()))
            }
        }
        guard let target = args.resolveTargetOrReportError(env, io) else { return .fail }

        let node: ConventionalWindowParentCases
        switch args.root ? nil : target.windowOrNil {
            case let window?:
                switch window.windowParentCases {
                    case .floatingWindowsContainer(let it):
                        node = .floatingWindowsContainer(it)
                    case .tilingContainer(let it):
                        node = .tilingContainer(it)
                    case .macosFullscreenWindowsContainer,
                         .macosHiddenAppsWindowsContainer,
                         .macosMinimizedWindowsContainer:
                        let msg = "Can't change layout for macOS minimized, fullscreen windows or windows or hidden apps. " +
                            "This behavior is subject to change"
                        return .fail(io.err(msg))
                    case .unbound, .macosPopupWindowsContainer:
                        return .fail(io.err(bugPrompt()))
                }
            case nil:
                node = .tilingContainer(target.workspace.rootTilingContainer)
        }

        let matches = { (it: LayoutCmdArgs.LayoutDescription) in
            node.bspMonocleMatchesDescription(it, target.workspace) ?? node.matchesDescription(it)
        }
        let targetDescription = args.toggleBetween.val.first(where: { !matches($0) })
            ?? args.toggleBetween.val.first.orDie()
        if matches(targetDescription) {
            switch args.failIfNoop {
                case true: return .fail
                case false:
                    let msg = "Already in the requested \(targetDescription.rawValue) mode. " +
                        "Tip: use --fail-if-noop to exit with non-zero exit code"
                    return .succ(io.err(msg))
            }
        }
        let result = await apply(targetDescription, node, target, io)
        if result == .succ {
            let window = args.root ? nil : target.windowOrNil
            broadcastEvent(.layoutChanged(
                windowId: window?.windowId,
                workspace: target.workspace.name,
                layout: currentLayoutString(window: window, workspace: target.workspace),
            ))
        }
        return result
    }

    @MainActor private func apply(
        _ targetDescription: LayoutCmdArgs.LayoutDescription,
        _ node: ConventionalWindowParentCases,
        _ target: LiveFocus,
        _ io: CmdIo,
    ) async -> BinaryExitCode {
        if config.tilingInsertionMode == .bsp, let container = node.tilingContainerOrNil {
            // In 'bsp' an accordion is the whole workspace's monocle, like bspwm's `desktop -l monocle`.
            // Stacking a single two-window container instead would be of little use
            switch targetDescription {
                case .accordion, .h_accordion, .v_accordion:
                    target.workspace.isMonocle = true
                    target.workspace.monocleOrientation = switch targetDescription {
                        case .h_accordion: .h
                        case .v_accordion: .v
                        default: container.orientation
                    }
                    return .succ
                case .tiles:
                    target.workspace.isMonocle = false
                    return .succ
                case .h_tiles, .v_tiles: // Leave monocle, then rotate the container as usual
                    target.workspace.isMonocle = false
                case .horizontal, .vertical, .tiling, .floating:
                    break
            }
        }
        switch targetDescription {
            case .h_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .h, node: node)
            case .v_accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: .v, node: node)
            case .h_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .h, node: node)
            case .v_tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: .v, node: node)
            case .accordion:
                return changeTilingLayout(io, targetLayout: .accordion, targetOrientation: nil, node: node)
            case .tiles:
                return changeTilingLayout(io, targetLayout: .tiles, targetOrientation: nil, node: node)
            case .horizontal:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .h, node: node)
            case .vertical:
                return changeTilingLayout(io, targetLayout: nil, targetOrientation: .v, node: node)
            case .tiling:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                switch node {
                    case .tilingContainer:
                        return .succ // Nothing to do
                    case .floatingWindowsContainer(let container):
                        window.lastFloatingSize = (try? await window.getAxSize(.nonCancellable)) ?? window.lastFloatingSize
                        guard let workspace = container.nodeWorkspace else { return .fail(io.err(bugPrompt())) }
                        do {
                            try await window.relayoutWindow(on: workspace, .nonCancellable, forceTile: true)
                        } catch {
                            return .fail(io.err(bugPrompt()))
                        }
                        return .succ
                }
            case .floating:
                guard let window = target.windowOrNil else { return .fail(io.err(noWindowIsFocused)) }
                let workspace = target.workspace
                window.bindAsFloatingWindow(to: workspace)
                if let size = window.lastFloatingSize { window.setAxFrame(nil, size) }
                return .succ
        }
    }
}

@MainActor var global_layoutForNextDetectedWindow: LayoutCmdArgs.LayoutDescription? = nil

/// Layout reported by the 'layout-changed' event. Same names as `%{window-layout}`, except that a 'bsp' monocle
/// workspace reports 'h_accordion'/'v_accordion', because that's what `layout accordion` means in 'bsp'
@MainActor func currentLayoutString(window: Window?, workspace: Workspace) -> String {
    if window?.parent is FloatingWindowsContainer { return LayoutCmdArgs.LayoutDescription.floating.rawValue }
    if config.tilingInsertionMode == .bsp && workspace.isMonocle {
        return switch workspace.monocleOrientation {
            case .h: LayoutCmdArgs.LayoutDescription.h_accordion.rawValue
            case .v: LayoutCmdArgs.LayoutDescription.v_accordion.rawValue
        }
    }
    return toLayoutString(tc: window?.parent as? TilingContainer ?? workspace.rootTilingContainer)
}

@MainActor private func changeTilingLayout(
    _ io: CmdIo,
    targetLayout: Layout?,
    targetOrientation: Orientation?,
    node: ConventionalWindowParentCases,
) -> BinaryExitCode {
    switch node {
        case .floatingWindowsContainer:
            return .fail(io.err("The window is non-tiling"))
        case .tilingContainer(let parent):
            let targetOrientation = targetOrientation ?? parent.orientation
            let targetLayout = targetLayout ?? parent.layout
            parent.layout = targetLayout
            parent.changeOrientation(targetOrientation)
            return .succ
    }
}

extension ConventionalWindowParentCases {
    /// `nil` when the description isn't about monocle, or when monocle doesn't apply
    @MainActor
    fileprivate func bspMonocleMatchesDescription(_ layout: LayoutCmdArgs.LayoutDescription, _ workspace: Workspace) -> Bool? {
        guard config.tilingInsertionMode == .bsp, let container = tilingContainerOrNil else { return nil }
        return switch layout {
            case .accordion:   workspace.isMonocle
            case .h_accordion: workspace.isMonocle && workspace.monocleOrientation == .h
            case .v_accordion: workspace.isMonocle && workspace.monocleOrientation == .v
            case .tiles:   !workspace.isMonocle
            case .h_tiles: !workspace.isMonocle && container.orientation == .h
            case .v_tiles: !workspace.isMonocle && container.orientation == .v
            case .horizontal, .vertical, .tiling, .floating: nil
        }
    }

    fileprivate func matchesDescription(_ layout: LayoutCmdArgs.LayoutDescription) -> Bool {
        return switch layout {
            case .accordion:   tilingContainerOrNil?.layout == .accordion
            case .tiles:       tilingContainerOrNil?.layout == .tiles
            case .horizontal:  tilingContainerOrNil?.orientation == .h
            case .vertical:    tilingContainerOrNil?.orientation == .v
            case .h_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .h } == true
            case .v_accordion: tilingContainerOrNil.map { $0.layout == .accordion && $0.orientation == .v } == true
            case .h_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .h } == true
            case .v_tiles:     tilingContainerOrNil.map { $0.layout == .tiles && $0.orientation == .v } == true
            case .tiling:      tilingContainerOrNil != nil
            case .floating:    floatingWindowsContainerOrNil != nil
        }
    }
}
