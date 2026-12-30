import 'dart:async';

import 'package:socket_io_client/socket_io_client.dart'
    as IO; // ignore: library_prefixes

import 'package:chess_app/core/constants/all_enum.dart';
import 'package:chess_app/features/main_menu/model/time_setting_model.dart';
import 'package:chess_app/features/chess_board/model/move_model.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

typedef RemoteClock = ({Duration white, Duration black, Sides? running});
typedef RemoteState = ({
  String fen,
  List<String> moves,
  Map<Sides, List<PieceTypes>> captured,
  ({int from, int to})? lastMove,
});
typedef RemoteMove = ({int from, int to, PieceTypes? promotion});
typedef RemoteMatchEnd = ({Sides winner, MatchResult result});

class SessionService extends ChangeNotifier {
  static const _tokenKey = "guest_token";
  static const _promotionCodes = {
    PieceTypes.knight: "n",
    PieceTypes.bishop: "b",
    PieceTypes.rook: "r",
    PieceTypes.queen: "q",
  };
  static final _promotionTypes = {
    for (final e in _promotionCodes.entries) e.value: e.key,
  };
  static final _pieceTypes = {..._promotionTypes, "p": PieceTypes.pawn};

  late final IO.Socket _socket = _createSocket();

  bool _isOnline = false;
  bool get isOnline => _isOnline;
  MatchMakingStatus? _matchMakingStatus;
  MatchMakingStatus? get matchMakingStatus => _matchMakingStatus;
  bool _matchInProgress = false;
  bool get matchInProgress => _matchInProgress;

  String? _matchId;
  Sides _playerSide = Sides.white;
  Sides get playerSide => _playerSide;

  final StreamController<RemoteMove> _opponentMoveController =
      StreamController<RemoteMove>.broadcast();
  Stream<RemoteMove> get opponentMoveStream => _opponentMoveController.stream;

  final ValueNotifier<RemoteClock?> clock = ValueNotifier(null);
  final ValueNotifier<RemoteState?> remoteState = ValueNotifier(null);
  // A notifier, so an early start isn't lost
  final ValueNotifier<bool> matchStarted = ValueNotifier(false);
  // A notifier, so a result arriving during loading isn't lost
  final ValueNotifier<RemoteMatchEnd?> matchEnd = ValueNotifier(null);

  String _gameMode = "pvp";
  String get gameMode => _gameMode;
  TimeMode _timeMode = TimeMode.normal;
  TimeMode get timeMode => _timeMode;
  TimeSetting _timeSetting = TimeSetting(10, 0);
  TimeSetting get timeSetting => _timeSetting;

  IO.Socket _createSocket() {
    final socket = IO.io(
      "http://localhost:3000",
      IO.OptionBuilder()
          .setTransports(["websocket"])
          .disableAutoConnect()
          .build(),
    );

    socket.onConnect((_) {
      _isOnline = true;
      // Also covers a match that ended while we were away
      if (_matchInProgress) requestSync();
    });

    socket.on("match:state", _onMatchState);

    socket.onDisconnect((_) {
      _isOnline = false;
      // The server drops us from the queue on disconnect
      if (_matchMakingStatus == MatchMakingStatus.pending) {
        _matchMakingStatus = MatchMakingStatus.cancelled;
        notifyListeners();
      }
    });

    socket.on("session", (data) async {
      final token = data["token"] as String;
      socket.auth = {"token": token}; // used by automatic reconnects
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, token);
    });

    socket.on("match:found", _onMatchFound);
    socket.on("match:start", (data) {
      if (data["matchId"] != _matchId) return;
      _syncClock(data);
      matchStarted.value = true;
    });
    socket.on("queue:error", _onQueueError);
    socket.on("move:made", _onMoveMade);
    socket.on("match:ended", _onMatchEnded);

    return socket;
  }

  Future<void> connectSocket() async {
    final prefs = await SharedPreferences.getInstance();
    final token = prefs.getString(_tokenKey);
    _socket.auth = {"token": ?token};
    _socket.connect();
  }

  void disconnectSocket() {
    _matchId = null;
    _matchInProgress = false;
    _playerSide = Sides.white; // so offline games don't inherit black
    _socket.disconnect();
  }

  void joinMatchMaking() {
    _matchMakingStatus = MatchMakingStatus.pending;
    notifyListeners();
    _socket.emit("queue:join");
  }

  void requestSync() {
    _socket.emitWithAck(
      "match:sync",
      {"matchId": _matchId},
      ack: (res) {
        if (res["error"] == null) _onMatchState(res);
      },
    );
  }

  void leaveMatchMaking() {
    _matchMakingStatus = MatchMakingStatus.cancelled;
    _socket.emit("queue:leave");
  }

  void _onMatchFound(dynamic data) {
    clock.value = null;
    remoteState.value = null;
    matchStarted.value = false;
    matchEnd.value = null;
    _matchId = data["matchId"] as String;
    _playerSide = data["color"] == "white" ? Sides.white : Sides.black;
    _matchInProgress = true;
    _matchMakingStatus = MatchMakingStatus.matchFound;
    notifyListeners();
  }

  void _onMatchState(dynamic data) {
    // Reload (no _matchId yet) is to-do 2.2
    if (_matchId == null || data["matchId"] != _matchId) return;

    List<PieceTypes> pieces(String color) => [
      for (final p in data["captured"][color]) _pieceTypes[p]!,
    ];
    final last = data["lastMove"];

    _syncClock(data);
    remoteState.value = (
      fen: data["fen"] as String,
      moves: List<String>.from(data["moves"]),
      captured: {Sides.white: pieces("white"), Sides.black: pieces("black")},
      lastMove: last == null
          ? null
          : (
              from: Squares.fromNotation(last["from"])!.index,
              to: Squares.fromNotation(last["to"])!.index,
            ),
    );

    if (data["status"] == "ended") {
      _onMatchEnded(data);
    } else if (data["started"] == true) {
      matchStarted.value = true;
    } else {
      sendMatchReady(); // a disconnect clears our ready
    }
  }

  void _onMatchEnded(dynamic data) {
    if (data["matchId"] != _matchId) return;

    _matchInProgress = false;
    _syncClock(data);
    matchEnd.value = (
      winner: Sides.fromName(data["winner"] as String? ?? "") ?? Sides.color_NB,
      result: switch (data["reason"]) {
        "checkmate" => MatchResult.checkmate,
        "resign" || "abandoned" => MatchResult.resignation,
        _ => MatchResult.draw,
      },
    );
  }

  void _onQueueError(dynamic data) {
    debugPrint("queue:error ${data["error"]}");
    _matchMakingStatus = MatchMakingStatus.cancelled;
    notifyListeners();
  }

  void _syncClock(dynamic data) {
    final c = data["clock"];
    if (data["matchId"] != _matchId || c == null) return;

    clock.value = (
      white: Duration(milliseconds: (c["white"] as num).toInt()),
      black: Duration(milliseconds: (c["black"] as num).toInt()),
      running: Sides.fromName(c["running"] as String? ?? ""),
    );
  }

  void _onMoveMade(dynamic data) {
    // turn == my color means the opponent just moved
    _syncClock(data);
    if (data["matchId"] != _matchId || data["turn"] != _playerSide.name) return;

    _opponentMoveController.add((
      from: Squares.fromNotation(data["from"])!.index,
      to: Squares.fromNotation(data["to"])!.index,
      promotion: _promotionTypes[data["promotion"]],
    ));
  }

  void makeMove(MoveModel move) {
    if (!_isOnline) return;

    final isPromotion =
        move.moveFlag == MoveFlags.promotion ||
        move.moveFlag == MoveFlags.promotionCapture;

    _socket.emitWithAck(
      "move",
      {
        "from": Squares.fromIndex(move.from)!.notation,
        "to": Squares.fromIndex(move.to)!.notation,
        if (isPromotion) "promotion": _promotionCodes[move.piecePromotedTo],
      },
      ack: (res) {
        // TODO section 5: reload the position from the server
        if (res["error"] != null) debugPrint("move rejected: ${res["error"]}");
      },
    );
  }

  // Ack only: any payload would take the ack's place on the server
  void sendMatchReady() {
    if (!_isOnline || !_matchInProgress) return;

    _socket.emitWithAck(
      "match:ready",
      null,
      ack: (res) {
        if (res["error"] != null) {
          debugPrint("match:ready rejected: ${res["error"]}");
        }
      },
    );
  }

  void leaveMatch() {
    // Ack only, like match:ready. The reply is ignored since we disconnect right away
    if (_isOnline && _matchInProgress) {
      _socket.emitWithAck("resign", null, ack: (_) {});
    }
    disconnectSocket();
  }

  void updateGameMode(String mode) {
    _gameMode = mode;
  }

  void updateTimeMode(TimeMode mode) {
    _timeMode = mode;
  }

  void updateTimeSetting(TimeSetting setting) {
    _timeSetting = setting;
  }

  @override
  void dispose() {
    _socket.disconnect();
    _socket.dispose();
    _opponentMoveController.close();
    clock.dispose();
    remoteState.dispose();
    matchStarted.dispose();
    matchEnd.dispose();
    super.dispose();
  }
}
