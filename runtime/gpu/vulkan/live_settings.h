#pragma once
// Picture settings changed while the game runs (the ⚽ quick menu, runtime/ios/app.mm).
//
// The PES17_ switches are read once, when the renderer starts; these stand over them from
// the moment they are set. Written on the UI thread, read on the renderer's: each is a
// value of its own, so plain atomics are enough. "Unset" leaves the switch's answer.
#include <atomic>

namespace vk::live
{
    enum Crowd { kCrowdFull = 0, kCrowdReduced = 1, kCrowdOff = 2 };

    inline std::atomic<int> crowd{ -1 };          // a Crowd; -1 unset
    inline std::atomic<int> fsr{ -1 };            // 0 or 1; -1 unset
    inline std::atomic<int> fxaa{ -1 };           // 0 or 1; -1 unset
    inline std::atomic<float> sharpness{ -1.0f }; // RCAS's reduction in stops (0 the sharpest); below 0 unset
    // The scene scale in sixteenths of 1280x720 (12, 16, 20, 24, 30). Taken once, by the
    // renderer after a frame that drew the world (ApplySceneScale); 0 = nothing asked.
    inline std::atomic<int> sceneSixteenths{ 0 };
}
