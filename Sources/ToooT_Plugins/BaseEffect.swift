/*
 *  PROJECT ToooT (ToooT_Plugins)
 *  Copyright (c) 2026 mstits. Released under the MIT License (see LICENSE).
 *  AUv3 Modernization of legacy FillPlugs.
 */

import Foundation
import AVFoundation
import ToooT_Core

/// Base class for all modernized LegacyTracker effects.
open class ToooTBaseEffect: AUAudioUnit {

    // AUAudioUnit.parameterTree is declared read-only; subclasses that expose
    // automatable parameters (ReverbPlugin) need the setter to install their
    // tree, so the override carries its own backing storage. There is
    // deliberately NO shared placeholder parameter here: a "Wet/Dry Mix" at
    // address 0 that no render block reads is a false surface to the host —
    // it automates nothing and round-trips nothing real (D-86). Plugins with
    // real controls declare them against their own addresses and wire the
    // tree's implementorValueObserver/implementorValueProvider to the DSP state.
    private var _parameterTree: AUParameterTree?
    open override var parameterTree: AUParameterTree? {
        get { return _parameterTree }
        set { _parameterTree = newValue }
    }

    public override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
    }

    open override var internalRenderBlock: AUInternalRenderBlock {
        return { actionFlags, timestamp, frameCount, outputBusNumber, outputData, renderEvent, pullInputBlock in
            // Default passthrough logic for base class
            return noErr
        }
    }
}
