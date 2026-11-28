enum MeshConnectionStatus {
  disconnected,
  scanningBle,
  formingGroup,
  connectedOffline,
  reconnecting,
}

enum HelmetAudioStatus {
  phoneSpeakerOnly,
  connectingSco,
  helmetConnected,
  error,
}

class MeshState {
  final MeshConnectionStatus connectionStatus;
  final HelmetAudioStatus helmetStatus;
  final String? connectedHelmetName;
  final String groupCode;
  final String myAlias;
  final bool isLocalMuted;
  final bool isDeafened;
  final bool isSpeakingNow;
  final bool isLoopbackTest;
  final int txPackets;
  final int rxPackets;
  final double voxThreshold;
  final double playbackVolume;
  final String? statusMessage;

  const MeshState({
    this.connectionStatus = MeshConnectionStatus.disconnected,
    this.helmetStatus = HelmetAudioStatus.phoneSpeakerOnly,
    this.connectedHelmetName,
    this.groupCode = 'RODA-01',
    this.myAlias = 'Piloto',
    this.isLocalMuted = false,
    this.isDeafened = false,
    this.isSpeakingNow = false,
    this.isLoopbackTest = false,
    this.txPackets = 0,
    this.rxPackets = 0,
    this.voxThreshold = 0.04,
    this.playbackVolume = 0.75,
    this.statusMessage,
  });

  MeshState copyWith({
    MeshConnectionStatus? connectionStatus,
    HelmetAudioStatus? helmetStatus,
    String? connectedHelmetName,
    String? groupCode,
    String? myAlias,
    bool? isLocalMuted,
    bool? isDeafened,
    bool? isSpeakingNow,
    bool? isLoopbackTest,
    int? txPackets,
    int? rxPackets,
    double? voxThreshold,
    double? playbackVolume,
    String? statusMessage,
  }) {
    return MeshState(
      connectionStatus: connectionStatus ?? this.connectionStatus,
      helmetStatus: helmetStatus ?? this.helmetStatus,
      connectedHelmetName: connectedHelmetName ?? this.connectedHelmetName,
      groupCode: groupCode ?? this.groupCode,
      myAlias: myAlias ?? this.myAlias,
      isLocalMuted: isLocalMuted ?? this.isLocalMuted,
      isDeafened: isDeafened ?? this.isDeafened,
      isSpeakingNow: isSpeakingNow ?? this.isSpeakingNow,
      isLoopbackTest: isLoopbackTest ?? this.isLoopbackTest,
      txPackets: txPackets ?? this.txPackets,
      rxPackets: rxPackets ?? this.rxPackets,
      voxThreshold: voxThreshold ?? this.voxThreshold,
      playbackVolume: playbackVolume ?? this.playbackVolume,
      statusMessage: statusMessage ?? this.statusMessage,
    );
  }
}
