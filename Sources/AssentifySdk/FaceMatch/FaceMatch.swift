import Foundation
import UIKit
import AVFoundation
import Accelerate
import CoreImage

public class FaceMatch: UIViewController, CameraSetupDelegate, RemoteProcessingDelegate {

    // MARK: - UI / camera

    var guide: Guide = Guide()
    var countdownLabel: UIView?
    var countdownTimer: Timer?
    var previewView: PreviewView!
    var cameraFeedManager: CameraFeedManager!
    private let overlayView = OverlayView()
    private let displayFont = UIFont.systemFont(ofSize: 14.0, weight: .medium)
    private let edgeOffset: CGFloat = 2.0
    private let labelOffset: CGFloat = 10.0
    private var modelDataHandler: ModelDataHandler? =
        ModelDataHandler(modelFileInfo: Yolov5.modelInfo, labelsFileInfo: Yolov5.labelsInfo, isFront: true)
    private var result: Result?

    var motionRectF: [CGRect] = []
    var sendingFlags: [MotionType] = []
    var sendingFlagsZoom: [ZoomType] = []

    // MARK: - Config

    private var faceMatchDelegate: FaceMatchDelegate?
    private var configModel: ConfigModel?
    private var environmentalConditions: EnvironmentalConditions?
    private var apiKey: String
    private var performLivenessFace: Bool?
    private var performPassiveLivenessFace: Bool?
    private var performPassiveLivenessFaceChanged: Bool? = false
    /// Passive liveness value from the step config, restored after a timeout.
    private var originalPerformPassiveLivenessFace: Bool?
    private var saveCapturedVideoFace: Bool?
    private var storeImageStream: Bool?
    private var secondImage: String?
    private var stepId: Int?

    // MARK: - State

    private var remoteProcessing: RemoteProcessing?
    private var motion: MotionType = MotionType.NO_DETECT
    private var zoom: ZoomType = ZoomType.NO_DETECT

    private var detectIfRectFInsideTheScreen = DetectIfRectInsideTheScreen()
    private var isRectFInsideTheScreen: Bool = false
    private var showCountDown: Bool = true
    private var isCountDownStarted: Bool = true
    private var start = true
    private var canCheckLive = true
    private var isManual = false
    private var startCollectingClips = false

    private var faceQualityCheck = FaceQualityCheck()
    private var frontalFaceChecker = FrontalFaceChecker()

    private var faceEvent = FaceEvents.NO_DETECT
    private var eventCompletionList: [FaceEventStatus] = []
    private var audioPlayer = AssetsAudioPlayer()

    private var errorLiveView: UIView?
    private var successLiveView: UIView?
    private var activeLiveMove: UIView?
    private var frameCounter = 0
    private var frameCounterLivness = 0
    private var processEveryNFrames = 2
    private var currentImage: CVPixelBuffer?
    private var livnessRetryCount = 0

    var livenessCheckArray: [CVPixelBuffer] = []
    private var localLivenessLimit = 0

    // MARK: - Active liveness image capture

    /// Frontal frame (deep copy) captured during the active liveness session.
    /// Only read/written on the main thread.
    private var imageDuringActiveLiveness: CVPixelBuffer?

    /// Incremented each time a new active liveness session starts.
    /// Delayed callbacks from an older session compare against it and bail out.
    private var liveSessionId = 0

    // MARK: - Active liveness timeout (default 60 s)

    /// Default active liveness timeout in milliseconds (30 s).
    public static let defaultActiveLivenessTimeoutMs: Int = 60_000

    /// Active liveness timeout in milliseconds (same unit as Android).
    /// Values <= 0 fall back to `defaultActiveLivenessTimeoutMs`.
    /// Takes effect the next time the timeout is started.
    public var activeLivenessTimeoutMs: Int = FaceMatch.defaultActiveLivenessTimeoutMs {
        didSet {
            if activeLivenessTimeoutMs <= 0 {
                activeLivenessTimeoutMs = FaceMatch.defaultActiveLivenessTimeoutMs
            }
        }
    }

    public func setActiveLivenessTimeoutMs(_ timeoutMs: Int) {
        self.activeLivenessTimeoutMs = timeoutMs
    }

    public func getActiveLivenessTimeoutMs() -> Int {
        return self.activeLivenessTimeoutMs
    }

    /// Pending timeout. Only read/written on the main thread.
    private var activeLivenessTimeoutWorkItem: DispatchWorkItem?
    private var activeLivenessTimeoutArmed = false
    private var timeoutUploadInFlight = false

    /// Good frames collected while `start == true` (deep copies). Main thread only.
    private var highQualityBuffers: [CVPixelBuffer] = []
    private let highQualityBuffersLimit = 12
    private var highQualityFrameCounter = 0
    /// Middle frame of highQualityBuffers, kept even after the list is cleared. Main thread only.
    private var lastFaceBuffer: CVPixelBuffer?

    // MARK: - Init

    init(configModel: ConfigModel!,
         environmentalConditions: EnvironmentalConditions,
         apiKey: String,
         performLivenessFace: Bool,
         faceMatchDelegate: FaceMatchDelegate,
         secondImage: String,
         showCountDown: Bool,
         isManual: Bool
    ) {
        self.configModel = configModel
        self.environmentalConditions = environmentalConditions
        self.apiKey = apiKey
        self.performLivenessFace = performLivenessFace
        self.faceMatchDelegate = faceMatchDelegate
        self.secondImage = secondImage
        self.showCountDown = showCountDown
        self.isManual = isManual

        modelDataHandler?.customColor = ConstantsValues.DetectColor

        BugsnagObject.initialize(configModel: configModel)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setStepId(_ stepId: Int?) {
        self.stepId = stepId
        if self.stepId == nil {
            let steps = self.configModel?.stepDefinitions.filter { $0.stepDefinition == "FaceImageAcquisition" }
            if steps?.count == 1, let step = steps?.first {
                self.stepId = step.stepId
            } else {
                fatalError("Step ID is required because multiple 'FaceImage Acquisition' steps are present.")
            }
        }
        for item in self.configModel!.stepDefinitions {
            if let stepIdInt = self.stepId, stepIdInt == item.stepId {
                if performPassiveLivenessFace == nil {
                    performPassiveLivenessFace = item.customization.performLivenessDetection
                }
                if saveCapturedVideoFace == nil {
                    saveCapturedVideoFace = item.customization.saveCapturedVideo
                }
                if storeImageStream == nil {
                    storeImageStream = item.customization.storeImageStream
                }
            }
        }

        if originalPerformPassiveLivenessFace == nil {
            originalPerformPassiveLivenessFace = performPassiveLivenessFace
        }
        localLivenessLimit = (self.performPassiveLivenessFace ?? false) ? 12 : 0
    }

    // MARK: - Lifecycle

    public override func viewDidLoad() {
        guard modelDataHandler != nil else {
            fatalError("Failed to load model")
        }
        overlayView.clearsContextBeforeDrawing = true
        self.previewView = PreviewView()
        self.previewView.translatesAutoresizingMaskIntoConstraints = false
        self.previewView.contentMode = .scaleToFill
        view.addSubview(self.previewView)
        NSLayoutConstraint.activate([
            self.previewView.topAnchor.constraint(equalTo: view.topAnchor),
            self.previewView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            self.previewView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            self.previewView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        self.cameraFeedManager = CameraFeedManager(previewView: self.previewView, isFront: true)
        self.cameraFeedManager.checkCameraConfigurationAndStartSession()
        self.cameraFeedManager.delegate = self

        self.remoteProcessing = RemoteProcessing()

        if self.isManual {
            if environmentalConditions!.enableGuide {
                showGuide(color: self.environmentalConditions!.HoldHandColor)
            }
        } else {
            if isActiveLivenessConfigured() {
                self.fillCompletionMap()
            } else {
                eventCompletionList = []
            }

            if environmentalConditions!.enableGuide && !self.performLivenessFace! {
                showGuide(color: self.environmentalConditions!.HoldHandColor)
            }
        }

        UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
        UINavigationController.attemptRotationToDeviceOrientation()
    }

    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }
    public override var shouldAutorotate: Bool { false }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        cancelActiveLivenessTimeout()
    }

    deinit {
        activeLivenessTimeoutWorkItem?.cancel()
    }

    // MARK: - Helpers

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
    }

    private func isActiveLivenessConfigured() -> Bool {
        return (self.performLivenessFace ?? false)
            && self.environmentalConditions?.activeLiveType != ActiveLiveType.NONE
            && self.environmentalConditions?.activeLivenessCheckCount != 0
    }

    /// Must be called on main thread.
    private func showGuide(color: String) {
        if self.guide.faceSvgImageView == nil {
            self.guide.showFaceGuide(view: self.view)
        }
        self.guide.changeFaceColor(view: self.view, to: color, notTransmitting: self.start)
    }

    // MARK: - Camera frames

    func didCaptureCVPixelBuffer(_ pixelBuffer: CVPixelBuffer) {
        if self.isManual {
            handleManualFrame(pixelBuffer)
            return
        }

        if self.areAllEventsDone() {
            self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: ActiveLiveEvents.GOOD)
            DispatchQueue.main.async {
                self.clearLiveUi()
                self.errorLiveView?.removeFromSuperview()
                self.successLiveView?.removeFromSuperview()
            }
        }

        // Arm the timeout on the first frame of an active liveness session
        // (from the beginning, or after the switch to active liveness).
        // Once armed it keeps running until it fires, all moves are done, or the session stops.
        runOnMain {
            if self.isActiveLivenessRunning(),
               !self.activeLivenessTimeoutArmed,
               !self.timeoutUploadInFlight {
                self.startActiveLivenessTimeout()
            }
        }

        runModel(onPixelBuffer: pixelBuffer)
        openCvCheck(pixelBuffer: pixelBuffer)

        let cropRect = CGRect(x: 0, y: 0, width: 256, height: 256)
        let imageBrightnessChecker = cropPixelBuffer(pixelBuffer, toRect: cropRect)!.brightness

        DispatchQueue.main.async {
            self.faceMatchDelegate?.onEnvironmentalConditionsChange?(
                brightnessEvents: self.environmentalConditions!.checkConditions(brightness: imageBrightnessChecker),
                motion: self.motion,
                faceEvents: !self.start && self.areAllEventsDone() ? FaceEvents.GOOD : self.faceEvent,
                zoom: self.zoom,
                detectedFaces: self.faces(),
                isCentered: self.isRectFInsideTheScreen)
        }
    }

    private func handleManualFrame(_ pixelBuffer: CVPixelBuffer) {
        self.currentImage = pixelBuffer
        if environmentalConditions!.enableGuide {
            DispatchQueue.main.async {
                self.showGuide(color: self.environmentalConditions!.HoldHandColor)
            }
        }

        guard self.startCollectingClips, self.performPassiveLivenessFace == true else { return }

        if livenessCheckArray.count < self.localLivenessLimit {
            self.faceMatchDelegate?.onCollectingManualImages()
            frameCounterLivness += 1
            if frameCounterLivness % processEveryNFrames == 0 {
                appendLivenessFrame(pixelBuffer)
            }
        }

        if livenessCheckArray.count == self.localLivenessLimit {
            self.start = false
            self.startCollectingClips = false
            self.faceMatchDelegate?.onSend()
            convertClipsAndSend(fallbackBuffer: pixelBuffer, isManualCapture: false)
        }
    }

    private func appendLivenessFrame(_ pixelBuffer: CVPixelBuffer) {
        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self = self else { return }
            if let copiedBuffer = copyPixelBuffer(pixelBuffer) {
                DispatchQueue.main.async {
                    self.livenessCheckArray.append(copiedBuffer)
                }
            }
        }
    }

    /// Keeps a deep copy of a good frame and updates lastFaceBuffer = middle frame.
    private func captureHighQualityFrame(_ pixelBuffer: CVPixelBuffer) {
        highQualityFrameCounter += 1
        guard highQualityFrameCounter % processEveryNFrames == 0 else { return }
        DispatchQueue.global(qos: .background).async { [weak self] in
            guard let self = self, let copy = copyPixelBuffer(pixelBuffer) else { return }
            DispatchQueue.main.async {
                guard self.start else { return }
                self.highQualityBuffers.append(copy)
                if self.highQualityBuffers.count > self.highQualityBuffersLimit {
                    self.highQualityBuffers.removeFirst()
                }
                self.lastFaceBuffer = self.highQualityBuffers[self.highQualityBuffers.count / 2]
            }
        }
    }

    // MARK: - Model

    @objc func runModel(onPixelBuffer pixelBuffer: CVPixelBuffer) {
        result = self.modelDataHandler?.runModel(onFrame: pixelBuffer)
        if result?.inferences.count == 0 {
            livenessCheckArray.removeAll()
            motionRectF.removeAll()
            sendingFlagsZoom.removeAll()
            sendingFlags.removeAll()
            motion = MotionType.NO_DETECT
            zoom = ZoomType.NO_DETECT
        }
        guard let displayResult = result else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        DispatchQueue.main.async {
            self.drawAfterPerformingCalculations(onInferences: displayResult.inferences,
                                                 withImageSize: CGSize(width: CGFloat(width), height: CGFloat(height)))
        }
    }

    func drawAfterPerformingCalculations(onInferences inferences: [Inference], withImageSize imageSize: CGSize) {
        self.overlayView.objectOverlays = []
        self.overlayView.setNeedsDisplay()
        var objectOverlays: [ObjectOverlay] = []
        for inference in inferences {
            if inference.className == "face" {
                motionRectF.append(inference.rect)
            }

            var convertedRect = inference.rect.applying(CGAffineTransform(
                scaleX: self.overlayView.bounds.size.width / imageSize.width,
                y: self.overlayView.bounds.size.height / imageSize.height))
            if convertedRect.origin.x < 0 { convertedRect.origin.x = self.edgeOffset }
            if convertedRect.origin.y < 0 { convertedRect.origin.y = self.edgeOffset }
            if convertedRect.maxY > self.overlayView.bounds.maxY {
                convertedRect.size.height = self.overlayView.bounds.maxY - convertedRect.origin.y - self.edgeOffset
            }
            if convertedRect.maxX > self.overlayView.bounds.maxX {
                convertedRect.size.width = self.overlayView.bounds.maxX - convertedRect.origin.x - self.edgeOffset
            }

            if inference.className == "face" {
                isRectFInsideTheScreen = detectIfRectFInsideTheScreen.isRectWithinMargins(rect: convertedRect)
            }

            let confidenceValue = Int(inference.confidence * 100.0)
            let string = "\(inference.className) (\(confidenceValue)%)"
            let size = string.size(usingFont: self.displayFont)
            objectOverlays.append(ObjectOverlay(name: string, borderRect: convertedRect,
                                                nameStringSize: size, color: inference.displayColor,
                                                font: self.displayFont))
        }
        self.draw(objectOverlays: objectOverlays)
    }

    func draw(objectOverlays: [ObjectOverlay]) {
        self.overlayView.objectOverlays = objectOverlays
        self.overlayView.setNeedsDisplay()
        self.overlayView.frame = self.view.bounds
        self.overlayView.backgroundColor = UIColor.clear
        if environmentalConditions!.enableDetect && start && self.areAllEventsDone() {
            self.view.addSubview(self.overlayView)
        } else {
            self.overlayView.removeFromSuperview()
        }
    }

    // MARK: - Quality / liveness checks

    func openCvCheck(pixelBuffer: CVPixelBuffer) {
        let cropRect = CGRect(x: 0, y: 0, width: 256, height: 256)
        let croppedBuffer = cropPixelBuffer(pixelBuffer, toRect: cropRect)!
        let brightnessGood = environmentalConditions!.checkConditions(brightness: croppedBuffer.brightness) == BrightnessEvents.Good

        if motionRectF.count >= 2 {
            let rect1 = motionRectF[motionRectF.count - 2]
            let rect2 = motionRectF[motionRectF.count - 1]
            motion = calculateFaceMotion(rect1: rect1, rect2: rect2)
            zoom = calculatePercentageChangeWidth(rect: rect2, pixelBuffer: pixelBuffer)
        }

        frameCounter += 1
        if frameCounter % processEveryNFrames == 0,
           let downscaledBuffer = downscalePixelBuffer(pixelBuffer, scaleFactor: 0.3) {

            // Head pose / quality (ACTIONS) + frontal frame capture
            faceQualityCheck.checkQualityAction(pixelBuffer: downscaledBuffer) { faceEvent in
                DispatchQueue.main.async {
                    self.faceEvent = faceEvent
                    guard self.isActiveLivenessConfigured() else { return }

                    // Capture the selfie only while active liveness is running
                    // (before and between the moves), same as Android.
                    if self.performPassiveLivenessFaceChanged == true,
                       !self.areAllEventsDone(),
                       faceEvent == FaceEvents.GOOD,
                       self.hasFace(),
                       self.isRectFInsideTheScreen {
                        self.captureActiveLivenessFrame(pixelBuffer, downscaled: downscaledBuffer)
                    }

                    if !self.areAllEventsDone(),
                       self.canCheckLive,
                       self.environmentalConditions?.activeLiveType == ActiveLiveType.ACTIONS {
                        self.isSpecificItemFlagEqualToActions(targetEvent: faceEvent)
                    }
                }
            }

            // Wink / blink
            if self.environmentalConditions?.activeLiveType == ActiveLiveType.WINK
                || self.environmentalConditions?.activeLiveType == ActiveLiveType.BLINK {
                faceQualityCheck.checkQualityWinkAndBLINK(pixelBuffer: downscaledBuffer) { faceEvent in
                    DispatchQueue.main.async {
                        guard self.isActiveLivenessConfigured(),
                              !self.areAllEventsDone(),
                              self.canCheckLive else { return }
                        self.isSpecificItemFlagEqualToWinkAndBLINK(targetEvent: faceEvent)
                    }
                }
            }
        }

        let readyToSend = motion == MotionType.SENDING
            && zoom == ZoomType.SENDING
            && isRectFInsideTheScreen
            && brightnessGood
            && self.faceEvent == FaceEvents.GOOD

        if readyToSend {
            modelDataHandler?.customColor = ConstantsValues.DetectColor
            sendingFlags.append(MotionType.SENDING)
            sendingFlagsZoom.append(ZoomType.SENDING)
            if self.performPassiveLivenessFace == true, livenessCheckArray.count < self.localLivenessLimit {
                frameCounterLivness += 1
                if frameCounterLivness % processEveryNFrames == 0 {
                    appendLivenessFrame(pixelBuffer)
                }
            }
            if self.start {
                captureHighQualityFrame(pixelBuffer)
            }
            if environmentalConditions!.enableGuide && self.areAllEventsDone() {
                DispatchQueue.main.async { self.showGuide(color: ConstantsValues.DetectColor) }
            }
        } else {
            modelDataHandler?.customColor = environmentalConditions!.HoldHandColor
            sendingFlags.removeAll()
            sendingFlagsZoom.removeAll()
            livenessCheckArray.removeAll()
            if self.start {
                DispatchQueue.main.async { self.highQualityBuffers.removeAll() }
            }
            if environmentalConditions!.enableGuide && self.areAllEventsDone() {
                DispatchQueue.main.async { self.showGuide(color: self.environmentalConditions!.HoldHandColor) }
            }
        }

        if self.showCountDown {
            if !hasFace() || !isRectFInsideTheScreen || self.faceEvent != FaceEvents.GOOD || self.zoom != ZoomType.SENDING {
                DispatchQueue.main.async {
                    self.countdownLabel?.removeFromSuperview()
                    self.countdownTimer?.invalidate()
                    self.isCountDownStarted = true
                }
            }
        }

        guard readyToSend,
              start,
              self.areAllEventsDone(),
              sendingFlags.count > environmentalConditions!.MotionLimitFace,
              sendingFlagsZoom.count > FaceZoomLimit,
              livenessCheckArray.count == self.localLivenessLimit,
              hasFace() else { return }

        if self.showCountDown {
            guard self.isCountDownStarted else { return }
            self.isCountDownStarted = false
            DispatchQueue.main.async {
                (self.countdownLabel, self.countdownTimer) = self.guide.showFaceTimer(
                    view: self.view,
                    initialTextColorHex: self.environmentalConditions!.CountDownNumbersColor
                ) {
                    self.isCountDownStarted = true
                    self.start = false
                    self.faceMatchDelegate?.onSend()
                    self.convertClipsAndSend(fallbackBuffer: pixelBuffer, isManualCapture: false)
                }
            }
        } else {
            self.start = false
            self.faceMatchDelegate?.onSend()
            convertClipsAndSend(fallbackBuffer: pixelBuffer, isManualCapture: false)
        }
    }

    /// Stores a deep copy of a frontal frame for the active liveness selfie. Main thread only.
    private func captureActiveLivenessFrame(_ pixelBuffer: CVPixelBuffer, downscaled: CVPixelBuffer) {
        // Fallback: keep the first GOOD frame immediately so we never end up with nil.
        if imageDuringActiveLiveness == nil, let copy = copyPixelBuffer(pixelBuffer) {
            imageDuringActiveLiveness = copy
        }

        let session = liveSessionId
        frontalFaceChecker.check(downscaled, orientation: .up) { [weak self] result in
            guard let self = self else { return }
            // If your result type exposes a frontal flag (e.g. result.isFrontal),
            // check it here as well so non-frontal frames are skipped.
            guard let _ = result else { return }
            guard let copy = copyPixelBuffer(pixelBuffer) else { return }
            DispatchQueue.main.async {
                guard session == self.liveSessionId else { return } // stale session
                guard !self.areAllEventsDone() else { return }       // moves already finished
                self.imageDuringActiveLiveness = copy
            }
        }
    }

    /// Selfie for the request: active liveness frame if available, otherwise the given frame.
    private func activeSelfieData(fallback pixelBuffer: CVPixelBuffer) -> Data? {
        if self.performPassiveLivenessFaceChanged == true,
           let img = self.imageDuringActiveLiveness,
           let data = convertPixelToDataImage(pixelBuffer: img) {
            return data
        }
        return convertPixelToDataImage(pixelBuffer: pixelBuffer)
    }

    // MARK: - Sending

    private func convertClipsAndSend(fallbackBuffer: CVPixelBuffer, isManualCapture: Bool) {
        let buffers = self.livenessCheckArray
        // Read on main because imageDuringActiveLiveness is main-thread state.
        var activeSelfie: Data?
        let readSelfie = { activeSelfie = self.activeSelfieData(fallback: fallbackBuffer) }
        if Thread.isMainThread { readSelfie() } else { DispatchQueue.main.sync(execute: readSelfie) }

        let converter = ParallelImageProcessing()
        converter.setPixelBuffers(buffers)
        converter.convertBuffers { [weak self] in
            guard let self = self else { return }
            let clips = converter.getClips()
            let selfie: Data? = clips.isEmpty ? activeSelfie : clips[clips.count / 2]
            guard let selfieImage = selfie else {
                self.reportError()
                return
            }
            self.sendFace(selfieImage: selfieImage, clips: clips, isManualCapture: isManualCapture)
        }
    }

    private func sendFace(selfieImage: Data, clips: [Data], isManualCapture: Bool) {
        guard let secondString = self.secondImage,
              let secondDataImage = base64ToData(secondString),
              let config = self.configModel,
              let stepId = self.stepId else {
            reportError()
            return
        }

        self.remoteProcessing?.starProcessingFace(
            url: BaseUrls.signalRHub + HubConnectionFunctions.etHubConnectionFunction(blockType: BlockType.FACE_MATCH),
            appConfiguration: config,
            stepIdString: String(stepId),
            selfieImage: selfieImage,
            livenessFrames: clips,
            secondImage: secondDataImage,
            isLivenessEnabled: self.performPassiveLivenessFace ?? false,
            retryCount: self.livnessRetryCount,
            isManualCapture: isManualCapture,
            isAutoCapture: !isManualCapture,
            connectionId: "ConnectionId",
            onProgress: { [weak self] progress in
                self?.faceMatchDelegate?.onUploadingProgress(progress: progress)
            }
        ) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let model):
                let endpoint = model?.destinationEndpoint ?? ""
                if let model = model {
                    self.onMessageReceived(eventName: endpoint, remoteProcessingModel: model)
                } else {
                    self.reportError()
                }
            case .failure(let error):
                    // {"ImageUrl": "<url>"} when the server failed and the image was uploaded, otherwise ""
                    let response = (error as NSError).userInfo[RemoteProcessing.imageUrlResponseKey] as? String ?? ""
                    self.start = true
                    self.onMessageReceived(
                        eventName: HubConnectionTargets.ON_ERROR,
                        remoteProcessingModel: RemoteProcessingModel(
                            destinationEndpoint: HubConnectionTargets.ON_ERROR,
                            response: response,
                            error: EventsErrorMessages.OnErrorMessage,
                            success: false
                        ))
            }
        }
    }

    private func reportError(response: String = "") {
        DispatchQueue.main.async { self.start = true }
        self.onMessageReceived(
            eventName: HubConnectionTargets.ON_ERROR,
            remoteProcessingModel: RemoteProcessingModel(
                destinationEndpoint: HubConnectionTargets.ON_ERROR,
                response: response,
                error: EventsErrorMessages.OnErrorMessage,
                success: false))
    }

    // MARK: - Server messages

    func onMessageReceived(eventName: String, remoteProcessingModel: RemoteProcessingModel) {
        DispatchQueue.main.async {
            self.motionRectF.removeAll()
            self.sendingFlags.removeAll()
            self.sendingFlagsZoom.removeAll()
            self.livenessCheckArray.removeAll()

            if eventName == HubConnectionTargets.ON_COMPLETE {
                self.cancelActiveLivenessTimeout()

                // Shared retry helper
                func retry(_ message: String) {
                    remoteProcessingModel.error = message
                    self.faceMatchDelegate?.onRetry(dataModel: remoteProcessingModel)
                    self.start = true
                }

                // 1. Missing response → retry instead of crashing on `response!`
                guard let responseString = remoteProcessingModel.response,
                      !responseString.isEmpty else {
                    retry(EventsErrorMessages.OnRetryFaceMessage)
                    return
                }

                // 2. Parsing failed → retry
                //    (if fromJsonString throws, write: try? FaceExtractedModel.fromJsonString(...))
                guard let faceExtractedModel = FaceExtractedModel.fromJsonString(responseString: responseString) else {
                    retry(EventsErrorMessages.OnRetryFaceMessage)
                    return
                }

                let faceResponseModel = FaceResponseModel(
                    destinationEndpoint: remoteProcessingModel.destinationEndpoint,
                    faceExtractedModel: faceExtractedModel,
                    error: remoteProcessingModel.error,
                    success: remoteProcessingModel.success
                )
                self.faceMatchDelegate?.onComplete(dataModel: faceResponseModel)
                self.start = false
            } else if eventName == HubConnectionTargets.ON_RETRY {
                self.start = true
                remoteProcessingModel.error = EventsErrorMessages.OnRetryFaceMessage
                self.faceMatchDelegate?.onRetry(dataModel: remoteProcessingModel)

            } else if eventName == HubConnectionTargets.ON_LIVENESS_UPDATE {
                self.livnessRetryCount += 1
                self.start = true
                remoteProcessingModel.error = EventsErrorMessages.OnLivenessFaceUpdateMessage
                self.faceMatchDelegate?.onLivenessUpdate?(dataModel: remoteProcessingModel)

                if !self.isManual,
                   self.livnessRetryCount == self.environmentalConditions?.faceLivenessRetryCount {
                    self.switchToActiveLiveness()
                }

            } else {
                self.start = true
                switch eventName {
                case HubConnectionTargets.ON_ERROR:
                    remoteProcessingModel.error = EventsErrorMessages.OnErrorMessage
                    self.faceMatchDelegate?.onError(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_CLIP_PREPARATION_COMPLETE:
                    self.faceMatchDelegate?.onClipPreparationComplete?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_STATUS_UPDATE:
                    self.faceMatchDelegate?.onStatusUpdated?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_UPDATE:
                    self.faceMatchDelegate?.onUpdated?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_CARD_DETECTED:
                    self.faceMatchDelegate?.onCardDetected?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_MRZ_EXTRACTED:
                    self.faceMatchDelegate?.onMrzExtracted?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_MRZ_DETECTED:
                    self.faceMatchDelegate?.onMrzDetected?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_NO_MRZ_EXTRACTED:
                    self.faceMatchDelegate?.onNoMrzDetected?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_FACE_DETECTED:
                    self.faceMatchDelegate?.onFaceDetected?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_NO_FACE_DETECTED:
                    self.faceMatchDelegate?.onNoFaceDetected?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_FACE_EXTRACTED:
                    self.faceMatchDelegate?.onFaceExtracted?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_QUALITY_CHECK_AVAILABLE:
                    self.faceMatchDelegate?.onQualityCheckAvailable?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_DOCUMENT_CAPTURED:
                    self.faceMatchDelegate?.onDocumentCaptured?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_DOCUMENT_CROPPED:
                    self.faceMatchDelegate?.onDocumentCropped?(dataModel: remoteProcessingModel)
                case HubConnectionTargets.ON_UPLOAD_FAILED:
                    self.faceMatchDelegate?.onUploadFailed?(dataModel: remoteProcessingModel)
                default:
                    break
                }
            }
        }
    }

    /// Clean switch from passive to active liveness. Main thread only.
    private func switchToActiveLiveness() {
        self.livnessRetryCount = 0
        self.environmentalConditions?.activeLivenessCheckCount = 2
        self.environmentalConditions?.activeLiveType = ActiveLiveType.ACTIONS
        self.performLivenessFace = true
        self.performPassiveLivenessFace = false
        self.performPassiveLivenessFaceChanged = true
        self.localLivenessLimit = 0

        // Close the gap where start == true and the event list is still empty.
        self.start = false

        // Remove any leftover UI. NOTE: resetActiveLive() is NOT called anymore:
        // it played the "wrong" sound and re-randomized the moves 3 s later.
        self.countdownLabel?.removeFromSuperview()
        self.countdownTimer?.invalidate()
        self.isCountDownStarted = true
        self.errorLiveView?.removeFromSuperview(); self.errorLiveView = nil
        self.successLiveView?.removeFromSuperview(); self.successLiveView = nil

        self.fillCompletionMap()

        // Active liveness just switched on: drop any old timeout so a fresh one
        // (activeLivenessTimeoutMs) is armed on the next frame.
        self.cancelActiveLivenessTimeout()
    }

    func onVideCreated(videoBase64: String) {
    }

    // MARK: - Faces

    func hasFace() -> Bool {
        return faces() == 1
    }

    func faces() -> Int {
        guard let result = self.result, let conditions = self.environmentalConditions else { return 0 }
        return result.inferences.filter { item in
            item.className == "face" && conditions.isPredictionValid(confidence: item.confidence)
        }.count
    }

    // MARK: - Active liveness flow

    func fillCompletionMap() {
        runOnMain {
            self.liveSessionId += 1                 // invalidates delayed callbacks of old sessions
            self.start = false
            self.canCheckLive = true
            self.imageDuringActiveLiveness = nil    // never reuse an image from an old attempt
            self.activeLiveMove?.removeFromSuperview()
            self.activeLiveMove = nil
            self.eventCompletionList.removeAll()

            for event in getRandomEvents(activeLiveType: self.environmentalConditions!.activeLiveType,
                                         activeLivenessCheckCount: self.environmentalConditions!.activeLivenessCheckCount) {
                switch event {
                case .PITCH_UP:   self.eventCompletionList.append(FaceEventStatus(event: .PITCH_UP, isCompleted: false))
                case .PITCH_DOWN: self.eventCompletionList.append(FaceEventStatus(event: .PITCH_DOWN, isCompleted: false))
                case .YAW_RIGHT:  self.eventCompletionList.append(FaceEventStatus(event: .YAW_RIGHT, isCompleted: false))
                case .YAW_LEFT:   self.eventCompletionList.append(FaceEventStatus(event: .YAW_LEFT, isCompleted: false))
                case .WINK_LEFT:  self.eventCompletionList.append(FaceEventStatus(event: .WINK_LEFT, isCompleted: false))
                case .WINK_RIGHT: self.eventCompletionList.append(FaceEventStatus(event: .WINK_RIGHT, isCompleted: false))
                case .BLINK:      self.eventCompletionList.append(FaceEventStatus(event: .BLINK, isCompleted: false))
                case .GOOD:       break
                }
            }
            self.nextMove()
        }
    }

    func isSpecificItemFlagEqualToActions(targetEvent: FaceEvents) {
        guard let firstUncompleted = eventCompletionList.first(where: { !$0.isCompleted }) else { return }
        if firstUncompleted.event == targetEvent {
            firstUncompleted.isCompleted = true
            self.successActiveLive()
        } else if targetEvent != .NO_DETECT &&
                    targetEvent != .GOOD &&
                    targetEvent != .BLINK &&
                    targetEvent != .ROLL_RIGHT &&
                    targetEvent != .ROLL_LEFT &&
                    targetEvent != .WINK_LEFT &&
                    targetEvent != .WINK_RIGHT {
            if self.errorLiveView == nil {
                resetActiveLive()
            }
        }
    }

    func isSpecificItemFlagEqualToWinkAndBLINK(targetEvent: FaceEvents) {
        guard let firstUncompleted = eventCompletionList.first(where: { !$0.isCompleted }) else { return }
        if firstUncompleted.event == targetEvent {
            firstUncompleted.isCompleted = true
            self.successActiveLive()
        } else if targetEvent != .NO_DETECT &&
                    targetEvent != .GOOD &&
                    targetEvent != .ROLL_RIGHT &&
                    targetEvent != .ROLL_LEFT &&
                    targetEvent != .PITCH_UP &&
                    targetEvent != .PITCH_DOWN &&
                    targetEvent != .YAW_LEFT &&
                    targetEvent != .YAW_RIGHT {
            if self.errorLiveView == nil {
                resetActiveLive()
            }
        }
    }

    /// Main thread only.
    private func successActiveLive() {
        guard self.canCheckLive else { return }
        self.canCheckLive = false
        let session = liveSessionId

        self.audioPlayer.playAudio(fileName: ConstantsValues.AudioFaceSuccess)
        self.clearLiveUi()
        self.successLiveView?.removeFromSuperview()
        self.successLiveView = nil

        if areAllEventsDone() {
            // All moves completed in time: no timeout needed
            cancelActiveLivenessTimeout()
            start = true
            if self.environmentalConditions!.enableGuide {
                self.showGuide(color: self.environmentalConditions!.HoldHandColor)
            }
        } else {
            self.successLiveView = self.guide.showSuccessLiveCheck(view: self.view)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
                guard let self = self, session == self.liveSessionId else { return }
                self.canCheckLive = true
                self.nextMove()
            }
        }
    }

    /// Main thread only.
    func resetActiveLive() {
        guard self.canCheckLive else { return }
        self.canCheckLive = false
        let session = liveSessionId

        self.audioPlayer.playAudio(fileName: ConstantsValues.AudioWrong)
        self.clearLiveUi()
        self.successLiveView?.removeFromSuperview()
        self.successLiveView = nil
        self.errorLiveView = self.guide.showErrorLiveCheck(view: self.view)

        // Wrong move: start the timeout if it is not running yet,
        // but never restart it. When it expires -> deliverTimeoutRetry(...).
        if !self.activeLivenessTimeoutArmed && !self.timeoutUploadInFlight {
            self.startActiveLivenessTimeout()
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            guard let self = self else { return }
            self.errorLiveView?.removeFromSuperview()
            self.errorLiveView = nil
            guard session == self.liveSessionId else { return } // a newer session already started
            self.fillCompletionMap()
        }
    }

    func nextMove() {
        runOnMain {
            guard self.activeLiveMove == nil else { return }
            self.errorLiveView?.removeFromSuperview()
            self.successLiveView?.removeFromSuperview()

            guard let firstUncompleted = self.eventCompletionList.first(where: { !$0.isCompleted }) else { return }
            let key = firstUncompleted.event

            switch key {
            case .PITCH_UP:   self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .PITCH_UP)
            case .PITCH_DOWN: self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .PITCH_DOWN)
            case .YAW_RIGHT:  self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .YAW_RIGHT)
            case .YAW_LEFT:   self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .YAW_LEFT)
            case .WINK_LEFT:  self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .WINK_LEFT)
            case .WINK_RIGHT: self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .WINK_RIGHT)
            case .BLINK:      self.faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: .BLINK)
            default: break
            }

            self.activeLiveMove = self.guide.setActiveLiveMove(view: self.view, event: key)
        }
    }

    func areAllEventsDone() -> Bool {
        return !eventCompletionList.contains { !$0.isCompleted }
    }

    func clearLiveUi() {
        runOnMain {
            self.activeLiveMove?.removeFromSuperview()
            self.activeLiveMove = nil
        }
    }

    // MARK: - Active liveness timeout (activeLivenessTimeoutMs, default 30 s)
    // -> upload last face -> onRetry(ImageUrl)
    // The timeout is started once per active liveness session and is NOT
    // restarted by wrong moves (showErrorLiveCheck).

    private func isActiveLivenessRunning() -> Bool {
        return !self.isManual
            && self.isActiveLivenessConfigured()
            && !self.eventCompletionList.isEmpty
            && !self.areAllEventsDone()
    }

    /// Main thread only. Starts the countdown (activeLivenessTimeoutMs).
    private func startActiveLivenessTimeout() {
        activeLivenessTimeoutWorkItem?.cancel()
        let timeoutMs = self.activeLivenessTimeoutMs > 0
            ? self.activeLivenessTimeoutMs
            : FaceMatch.defaultActiveLivenessTimeoutMs
        let item = DispatchWorkItem { [weak self] in
            self?.onActiveLivenessTimeout()
        }
        activeLivenessTimeoutWorkItem = item
        activeLivenessTimeoutArmed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(timeoutMs), execute: item)
    }

    /// Main thread only.
    private func cancelActiveLivenessTimeout() {
        activeLivenessTimeoutWorkItem?.cancel()
        activeLivenessTimeoutWorkItem = nil
        activeLivenessTimeoutArmed = false
    }

    /// Runs on the main thread after activeLivenessTimeoutMs of unfinished active liveness.
    private func onActiveLivenessTimeout() {
        activeLivenessTimeoutWorkItem = nil
        activeLivenessTimeoutArmed = false
        guard self.isActiveLivenessRunning(), !self.timeoutUploadInFlight else {
            return
        }
        self.timeoutUploadInFlight = true

        guard let buffer = self.lastFaceBuffer else {
            // No good frame was captured: retry without an image
            deliverTimeoutRetry(imageUrl: nil)
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            guard let imageData = convertPixelToDataImage(pixelBuffer: buffer), !imageData.isEmpty else {
                self.deliverTimeoutRetry(imageUrl: nil)
                return
            }
            self.uploadTimeoutFaceImage(imageData) { url in
                self.deliverTimeoutRetry(imageUrl: url)
            }
        }
    }

    /// Uploads the face to blob storage and returns its url (or nil).
    private func uploadTimeoutFaceImage(_ imageData: Data, completion: @escaping (String?) -> Void) {
        guard let config = self.configModel else { completion(nil); return }

        let fileName = "face_\(Int(Date().timeIntervalSince1970 * 1000)).jpg"
        let fullPath = "\(config.tenantIdentifier)/\(config.blockIdentifier)/\(config.instanceId)/\(fileName)"
        guard let encodedPath = fullPath.addingPercentEncoding(withAllowedCharacters: .urlHostAllowed),
              let url = URL(string: "\(BaseUrls.blobUrl)v2/Document/UploadFile/userfiles/\(encodedPath)?skipValidator=true")
        else {
            completion(nil)
            return
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(self.apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(config.tenantIdentifier, forHTTPHeaderField: "x-tenant-identifier")
        request.setValue(config.blockIdentifier, forHTTPHeaderField: "x-block-identifier")
        request.setValue(config.instanceId, forHTTPHeaderField: "x-instance-id")
        request.setValue("text/plain", forHTTPHeaderField: "accept")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"asset\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: image/jpeg\r\n\r\n".data(using: .utf8)!)
        body.append(imageData)
        body.append("\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        request.httpBody = body

        BlobSession.shared.dataTask(with: request) { data, response, error in
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let data = data, !data.isEmpty,
                  let dict = (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) as? [String: Any],
                  let uploadedUrl = dict["url"] as? String
            else {
                completion(nil)
                return
            }
            completion(uploadedUrl)
        }.resume()
    }

    /// Sends onRetry with {"ImageUrl": "<url>"} on the main thread.
    private func deliverTimeoutRetry(imageUrl: String?) {
        DispatchQueue.main.async {
            self.timeoutUploadInFlight = false

            var responseJson = "{\"ImageUrl\":\"\"}"
            if let data = try? JSONSerialization.data(withJSONObject: ["ImageUrl": imageUrl ?? ""]),
               let json = String(data: data, encoding: .utf8) {
                responseJson = json
            }

            // Back to the normal server flow (capture -> send -> onLivenessUpdate ...)
            self.stopLocalActiveLiveness()

            self.faceMatchDelegate?.onRetry(dataModel: RemoteProcessingModel(
                destinationEndpoint: HubConnectionTargets.ON_ERROR,
                response: responseJson,
                error: EventsErrorMessages.OnErrorMessage,
                success: false))
        }
    }

    /// Turns local active liveness off and restores the original passive flow, so the
    /// next capture goes to the server and ON_LIVENESS_UPDATE / ON_RETRY / ON_COMPLETE
    /// drive everything again. Main thread only.
    private func stopLocalActiveLiveness() {
        // timers: bumping the session id makes the pending asyncAfter blocks in
        // resetActiveLive() / successActiveLive() bail out
        cancelActiveLivenessTimeout()
        liveSessionId += 1

        // active liveness off
        performLivenessFace = false
        canCheckLive = true
        eventCompletionList.removeAll()          // areAllEventsDone() == true, no re-arm
        activeLiveMove?.removeFromSuperview(); activeLiveMove = nil
        errorLiveView?.removeFromSuperview(); errorLiveView = nil
        successLiveView?.removeFromSuperview(); successLiveView = nil
        faceMatchDelegate?.onCurrentLiveMoveChange?(activeLiveEvents: ActiveLiveEvents.GOOD)

        // passive liveness back to the step config
        performPassiveLivenessFaceChanged = false
        imageDuringActiveLiveness = nil
        performPassiveLivenessFace = originalPerformPassiveLivenessFace ?? false
        localLivenessLimit = (performPassiveLivenessFace ?? false) ? 12 : 0

        // counters
        livnessRetryCount = 0

        // fresh capture
        highQualityBuffers.removeAll()
        lastFaceBuffer = nil
        livenessCheckArray.removeAll()
        motionRectF.removeAll()
        sendingFlags.removeAll()
        sendingFlagsZoom.removeAll()
        faceEvent = FaceEvents.NO_DETECT
        countdownLabel?.removeFromSuperview()
        countdownTimer?.invalidate()
        isCountDownStarted = true
        start = true

        if environmentalConditions?.enableGuide == true {
            showGuide(color: environmentalConditions!.HoldHandColor)
        }
    }

    // MARK: - Public

    public func stopScanning() {
        DispatchQueue.main.async {
            self.cancelActiveLivenessTimeout()
            self.audioPlayer.stopAudio()
        }
        self.previewView.stopSession()
        self.cameraFeedManager.stopSession()
    }

    public func takePicture() {
        guard start else { return }
        guard let image = self.currentImage else { return }

        result = self.modelDataHandler?.runModel(onFrame: image)

        guard hasFace() else {
            self.faceMatchDelegate?.onRetry(dataModel: RemoteProcessingModel(
                destinationEndpoint: HubConnectionTargets.ON_RETRY,
                response: "",
                error: EventsErrorMessages.OnRetryFaceMessage,
                success: false))
            return
        }

        if self.performPassiveLivenessFace == true {
            DispatchQueue.main.async {
                self.startCollectingClips = true
            }
        } else {
            self.start = false
            self.faceMatchDelegate?.onSend()
            guard let selfieImage = convertPixelToDataImage(pixelBuffer: image) else {
                reportError()
                return
            }
            sendFace(selfieImage: selfieImage, clips: [], isManualCapture: true)
        }
    }
}
