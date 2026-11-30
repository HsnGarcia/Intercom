import Flutter
import UIKit
import AVFoundation
import MultipeerConnectivity
import NetworkExtension

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let helmetAudioManager = HelmetAudioManager()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let messenger = engineBridge.applicationRegistrar.messenger()

    let audioChannel = FlutterMethodChannel(
      name: "com.motointercom.app/audio",
      binaryMessenger: messenger
    )
    audioChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "startHelmetSco":
        self.helmetAudioManager.requestMicAndStartHelmetSco { info in
          result(info)
        }
      case "stopHelmetSco":
        self.helmetAudioManager.stopHelmetSco()
        result(nil)
      case "playPcmFrame":
        if let typedData = call.arguments as? FlutterStandardTypedData {
          self.helmetAudioManager.playPcmFrame(typedData.data)
        }
        result(nil)
      case "setPlaybackVolume":
        if let vol = call.arguments as? Double {
          self.helmetAudioManager.setPlaybackVolume(Float(vol))
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let micChannel = FlutterEventChannel(
      name: "com.motointercom.app/mic_stream",
      binaryMessenger: messenger
    )
    micChannel.setStreamHandler(MicStreamHandler(manager: helmetAudioManager))

    let meshChannel = FlutterMethodChannel(
      name: "com.motointercom.app/mesh",
      binaryMessenger: messenger
    )
    meshChannel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "startMultipeerMesh":
        if let args = call.arguments as? [String: Any] {
          let groupCode = args["groupCode"] as? String ?? "RODA-01"
          let alias = args["alias"] as? String ?? "Piloto"
          self.helmetAudioManager.startMultipeerMesh(groupCode: groupCode, alias: alias)
        }
        result(nil)
      case "sendMultipeerAudio":
        if let typedData = call.arguments as? FlutterStandardTypedData {
          self.helmetAudioManager.sendMultipeerAudio(typedData.data)
        }
        result(nil)
      case "stopMultipeerMesh", "leaveWifiDirectGroup":
        self.helmetAudioManager.stopMultipeerMesh()
        result(nil)
      case "joinWifiDirectSsid":
        if let args = call.arguments as? [String: Any],
           let ssid = args["ssid"] as? String,
           let pass = args["passphrase"] as? String {
          self.helmetAudioManager.joinOfflineGroupWifi(ssid: ssid, passphrase: pass) { ok in
            result(ok)
          }
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let meshEvents = FlutterEventChannel(
      name: "com.motointercom.app/mesh_events",
      binaryMessenger: messenger
    )
    meshEvents.setStreamHandler(MeshEventStreamHandler(manager: helmetAudioManager))
  }
}

private final class MicStreamHandler: NSObject, FlutterStreamHandler {
  private weak var manager: HelmetAudioManager?
  init(manager: HelmetAudioManager) { self.manager = manager }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    manager?.setMicEventSink(events)
    let noError: FlutterError? = nil
    return noError
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    manager?.setMicEventSink(nil)
    let noError: FlutterError? = nil
    return noError
  }
}

private final class MeshEventStreamHandler: NSObject, FlutterStreamHandler {
  private weak var manager: HelmetAudioManager?
  init(manager: HelmetAudioManager) { self.manager = manager }
  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    manager?.setMeshEventSink(events)
    let noError: FlutterError? = nil
    return noError
  }
  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    manager?.setMeshEventSink(nil)
    let noError: FlutterError? = nil
    return noError
  }
}

// MARK: - HelmetAudioManager & Multipeer Mesh Implementation

final class HelmetAudioManager: NSObject {
    private let audioEngine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!
    private let playbackFormat = AVAudioFormat(
        standardFormatWithSampleRate: 16000,
        channels: 1
    )!

    private var micEventSink: FlutterEventSink?
    private var meshEventSink: FlutterEventSink?
    private var isCapturing = false
    private var playbackVolume: Float = 0.75

    // Estado de filtros DSP (HPF captura + LPF de-hiss reproducción)
    private var hpfPrevIn: Float = 0.0
    private var hpfPrevOut: Float = 0.0
    private var lpfPrevOut: Float = 0.0
    private var gateGain: Float = 1.0

    private let serviceType = "motomesh"
    private var myPeerId: MCPeerID?
    private var mcSession: MCSession?
    private var mcAdvertiser: MCNearbyServiceAdvertiser?
    private var mcBrowser: MCNearbyServiceBrowser?
    private var activeGroupCode: String = "RODA-01"

    func setMicEventSink(_ sink: FlutterEventSink?) {
        micEventSink = sink
        if sink == nil {
            stopAudioEngine()
        }
    }

    func setMeshEventSink(_ sink: FlutterEventSink?) {
        meshEventSink = sink
    }

    func setPlaybackVolume(_ volume: Float) {
        playbackVolume = max(0.0, min(2.0, volume))
    }

    func requestMicAndStartHelmetSco(completion: @escaping ([String: Any]) -> Void) {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            completion(startHelmetSco())
        case .denied:
            completion(["connected": false, "error": "Permiso de micrófono denegado en Ajustes"])
        case .undetermined:
            session.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        completion(self.startHelmetSco())
                    } else {
                        completion(["connected": false, "error": "Permiso de micrófono requerido"])
                    }
                }
            }
        @unknown default:
            completion(startHelmetSco())
        }
    }

    func startHelmetSco() -> [String: Any] {
        let session = AVAudioSession.sharedInstance()
        do {
            // .mixWithOthers + mode .default permite reproducir Spotify/Apple Music
            // al mismo tiempo sin pausar la música al activar el intercomunicador
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
            )
            try session.setPreferredSampleRate(16000)
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)

            let btInput = session.availableInputs?.first { input in
                input.portType == .bluetoothHFP
            }
            if let bt = btInput {
                try session.setPreferredInput(bt)
            }

            startAudioEngine()

            if let bt = btInput {
                return ["connected": true, "deviceName": bt.portName]
            }
            return ["connected": false, "deviceName": NSNull()]
        } catch {
            return ["connected": false, "error": error.localizedDescription]
        }
    }

    func stopHelmetSco() {
        stopAudioEngine()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func startAudioEngine() {
        if isCapturing { return }
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        if inputFormat.sampleRate <= 0 || inputFormat.channelCount == 0 {
            return
        }

        if !audioEngine.attachedNodes.contains(playerNode) {
            audioEngine.attach(playerNode)
        }
        playerNode.volume = 1.0
        audioEngine.mainMixerNode.outputVolume = 1.0
        audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: playbackFormat)

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 640, format: inputFormat) { [weak self] buffer, _ in
            guard let self = self, let sink = self.micEventSink else { return }
            let srcRate = inputFormat.sampleRate
            let dstRate = 16000.0
            let srcCount = Int(buffer.frameLength)
            if srcCount == 0 { return }

            var int16Samples = [Int16]()
            let step = srcRate / dstRate
            let halfWin = max(0, Int(step / 2.0))
            let outCount = Int(Double(srcCount) / step)
            if outCount <= 0 { return }
            int16Samples.reserveCapacity(outCount)

            // Coeficiente HPF ~110 Hz @ 16kHz para eliminar viento/zumbido grave
            let hpfAlpha: Float = 0.958
            // Compuerta suave contra ruido de fondo tipo radio (-42 dBFS)
            let gateThreshold: Float = 0.008

            if let floatData = buffer.floatChannelData?[0] {
                for i in 0..<outCount {
                    let center = Int(Double(i) * step)
                    let lo = max(0, center - halfWin)
                    let hi = min(srcCount - 1, center + halfWin)

                    // 1) Filtro anti-aliasing promedio en ventana antes de diezmado a 16kHz
                    var sum: Float = 0.0
                    let count = Float(hi - lo + 1)
                    for k in lo...hi {
                        sum += floatData[k]
                    }
                    let raw = sum / count

                    // 2) Filtro paso-alto (HPF) 110 Hz
                    let hpf = hpfAlpha * (self.hpfPrevOut + raw - self.hpfPrevIn)
                    self.hpfPrevIn = raw
                    self.hpfPrevOut = hpf

                    // 3) Expander / Noise Gate suave para silenciar siseo de fondo sin cortes bruscos
                    let absVal = abs(hpf)
                    let targetGain: Float = absVal >= gateThreshold ? 1.0 : max(0.12, absVal / gateThreshold)
                    self.gateGain = self.gateGain * 0.9 + targetGain * 0.1
                    let clean = max(-1.0, min(1.0, hpf * self.gateGain))
                    int16Samples.append(Int16(clean * 32767.0))
                }
            } else if let int16Data = buffer.int16ChannelData?[0] {
                for i in 0..<outCount {
                    let idx = min(Int(Double(i) * step), srcCount - 1)
                    int16Samples.append(int16Data[idx])
                }
            }

            if !int16Samples.isEmpty {
                let data = int16Samples.withUnsafeBytes { Data($0) }
                DispatchQueue.main.async {
                    sink(FlutterStandardTypedData(bytes: data))
                }
            }
        }

        do {
            try audioEngine.start()
            playerNode.play()
            isCapturing = true
        } catch {
            isCapturing = false
        }
    }

    private func stopAudioEngine() {
        if !isCapturing { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        playerNode.stop()
        audioEngine.stop()
        isCapturing = false
    }

    func playPcmFrame(_ data: Data) {
        if !isCapturing || data.count < 2 { return }
        let sampleCount = data.count / MemoryLayout<Int16>.size
        let frameCount = AVAudioFrameCount(sampleCount)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: frameCount) else {
            return
        }
        buffer.frameLength = frameCount
        if let dst = buffer.floatChannelData {
            // Filtro paso-bajo suave (~5.5 kHz @ 16kHz) para eliminar siseo agudo de radio
            let lpfAlpha: Float = 0.65
            let vol = playbackVolume
            data.withUnsafeBytes { rawPtr in
                if let src = rawPtr.bindMemory(to: Int16.self).baseAddress {
                    for i in 0..<sampleCount {
                        let norm = Float(src[i]) / 32768.0
                        self.lpfPrevOut = self.lpfPrevOut + lpfAlpha * (norm - self.lpfPrevOut)
                        dst[0][i] = tanhf(self.lpfPrevOut * vol)
                    }
                }
            }
            if !audioEngine.isRunning {
                try? audioEngine.start()
            }
            if !playerNode.isPlaying {
                playerNode.play()
            }
            playerNode.scheduleBuffer(buffer, completionHandler: nil)
        }
    }

    // MARK: MultipeerConnectivity

    func startMultipeerMesh(groupCode: String, alias: String) {
        stopMultipeerMesh()
        activeGroupCode = groupCode.uppercased()

        let baseName = alias.isEmpty ? UIDevice.current.name : alias
        let uniqueName = "\(baseName)-\(String(UUID().uuidString.prefix(4)))"
        let peer = MCPeerID(displayName: uniqueName)
        myPeerId = peer

        let session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .none)
        session.delegate = self
        mcSession = session

        let advertiser = MCNearbyServiceAdvertiser(
            peer: peer,
            discoveryInfo: ["group": activeGroupCode],
            serviceType: serviceType
        )
        advertiser.delegate = self
        advertiser.startAdvertisingPeer()
        mcAdvertiser = advertiser

        let browser = MCNearbyServiceBrowser(peer: peer, serviceType: serviceType)
        browser.delegate = self
        browser.startBrowsingForPeers()
        mcBrowser = browser
    }

    func sendMultipeerAudio(_ data: Data) {
        guard let session = mcSession, !session.connectedPeers.isEmpty else { return }
        try? session.send(data, toPeers: session.connectedPeers, with: .unreliable)
    }

    func stopMultipeerMesh() {
        mcAdvertiser?.stopAdvertisingPeer()
        mcAdvertiser = nil
        mcBrowser?.stopBrowsingForPeers()
        mcBrowser = nil
        mcSession?.disconnect()
        mcSession = nil
        myPeerId = nil
    }

    func joinOfflineGroupWifi(ssid: String, passphrase: String, completion: @escaping (Bool) -> Void) {
        let config = NEHotspotConfiguration(ssid: ssid, passphrase: passphrase, isWEP: false)
        config.joinOnce = true
        NEHotspotConfigurationManager.shared.apply(config) { error in
            completion(error == nil)
        }
    }
}

extension HelmetAudioManager: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let statusStr: String
        switch state {
        case .connected:
            statusStr = "connected"
        case .connecting:
            statusStr = "connecting"
        case .notConnected:
            statusStr = "disconnected"
        @unknown default:
            statusStr = "disconnected"
        }
        DispatchQueue.main.async { [weak self] in
            self?.meshEventSink?([
                "event": "peerState",
                "peerId": peerID.displayName,
                "alias": peerID.displayName,
                "state": statusStr
            ])
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        DispatchQueue.main.async { [weak self] in
            self?.meshEventSink?([
                "event": "audio",
                "peerId": peerID.displayName,
                "data": FlutterStandardTypedData(bytes: data)
            ])
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName resourceName: String, fromPeer peerID: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

extension HelmetAudioManager: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didReceiveInvitationFromPeer peerID: MCPeerID, withContext context: Data?, invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, mcSession)
    }
}

extension HelmetAudioManager: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard let session = mcSession, let myPeer = myPeerId else { return }
        if info?["group"] == activeGroupCode {
            if session.connectedPeers.contains(peerID) { return }
            // Evitar colisión si ambos iPhones se invitan al mismo tiempo
            if myPeer.displayName <= peerID.displayName {
                browser.invitePeer(peerID, to: session, withContext: nil, timeout: 15)
            }
        }
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
}
