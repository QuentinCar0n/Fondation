# Real iPhone and iPad screens in the Devices wall: feasibility

Date: 2026-12-15. Status: **not shipped**. The path exists but needs a USB cable and a camera
permission. Neither could be tested here, and Fondation's daemon cannot ask for the permission.

## The public path (no private entitlements)

QuickTime Player shows a USB-connected iPhone or iPad screen through CoreMediaIO:

1. Set `kCMIOHardwarePropertyAllowScreenCaptureDevices` to 1 on `kCMIOObjectSystemObject`.
2. A second or two later, each iOS device on a **USB cable** appears as an `AVCaptureDevice`
   of type `.external` with media type `.muxed` (model id "iOS Device").
3. An `AVCaptureSession` with that device as input and an `AVCaptureVideoDataOutput` gives
   `CMSampleBuffer`s of the device screen. These are the frames we would feed into the existing
   VideoToolbox encoder of `simstream.swift`, so tiles, the jump bar and the iPad viewer would work
   unchanged.

## What we found on this Mac (`bench/cmio-probe.swift`, observe only)

- Setting the property works (status 0).
- `devicectl` lists the iPad Pro (00008112-001079E422E8A01E) as "connected" and the iPhone 18 Pro
  Max (00008160-00016D041EE80036) as "unavailable". Neither is on USB: `system_profiler
  SPUSBDataType` shows no iPhone or iPad.
- The only external capture device is **"iPhone 18 Pro Max Camera"** (`video`, not `muxed`).
  That is Continuity Camera, the phone's **camera**, not its screen. Fondation must never open it.
  A real implementation must keep only `.muxed` devices whose model id is "iOS Device".
- Camera authorization for the calling process is "not determined" (0). The capture needs the
  user to grant camera access (TCC) to the process that opens the session.

## Why it is not shipped

- **USB only.** Screen capture devices do not exist over Wi-Fi. The iPad and iPhone here are not on
  a cable, so there is nothing to capture and nothing to measure.
- **Permission.** `fondationd` runs under launchd and cannot show the camera prompt. Capture would
  have to run in the Mac app (which can ask), or in a helper the app starts. That is a different
  process model from the simulator helper.
- **View only.** There is no public API to send touches to a physical device. The only route is
  an XCTest runner (WebDriverAgent style) installed on the device, which these devices must not
  receive. A real device tile would be view-only.
- **Latency.** We could not measure it without a cable. The capture runs at the device's
  refresh rate and adds the USB transport and one decode/encode. Expect more delay than the
  simulator path (which reads the framebuffer IOSurface directly), and measure before claiming
  a number.

## Proposed next step (when a device is on USB and the user agrees)

1. In the Mac app, add a "Show iPhone and iPad screens (USB)" switch in Settings, Devices. Turning
   it on asks for camera access once.
2. When on, the app sets the CMIO property, lists `.muxed` "iOS Device" captures, and adds them to
   the wall as view-only tiles. It encodes them with the same low-latency VideoToolbox setup and
   serves them to remote viewers through the daemon, as a new `kind=physical` device.
3. Measure the capture-to-client delay with `bench/stream-bench.swift` and record it here.
