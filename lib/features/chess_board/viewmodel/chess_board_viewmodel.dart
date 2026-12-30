import 'dart:async';

import 'package:chess_app/core/constants/all_enum.dart';
import 'package:chess_app/core/controllers/audio_controller.dart';
import 'package:chess_app/core/engine_interface/engine_bridge_factory.dart';
import 'package:chess_app/core/engine_interface/engine_bridge_interface.dart';
import 'package:chess_app/core/services/session_service.dart';
import 'package:chess_app/core/services/settings_service.dart';
import 'package:chess_app/features/chess_board/model/board_state_model.dart';
import 'package:chess_app/features/chess_board/model/move_model.dart';
import 'package:chess_app/features/chess_board/model/piece_model.dart';
import 'package:chess_app/core/services/match_manager_service.dart';
import 'package:chess_app/features/chess_board/helper/move_manager.dart';
import 'package:flutter/material.dart';

class ChessBoardViewmodel extends ChangeNotifier {
  final SettingsService _settingsService;
  final SessionService _sessionService;
  final MatchManagerService _matchManagerService;

  final AudioController _audioController = AudioController();
  final EngineBridgeInterface _engineBridge = getEngineBridge();
  final MoveManager _moveManager = MoveManager();

  StreamSubscription? _opponentMoveSubscription;
  late final StreamSubscription _redoSignalSubscription;

  // <--- State to control GUI --->
  late Sides _playerOneSide;
  Sides get playerOneSide => _playerOneSide;
  bool get isPOVTurn =>
      _playerOneSide == _matchManagerService.matchState.activeSide;
  bool get _isRemoteTurn =>
      _matchManagerService.isOnlineMatch &&
      !_matchManagerService.isPlayerOneTurn();
  bool get _endedOnline =>
      _matchManagerService.isOnlineMatch && _result != POVResult.ongoing;

  int _boardVersion = 0;
  int get boardVersion => _boardVersion;
  late BoardState _boardState;
  BoardState get boardState => _boardState;
  BoardState? _rollbackState;
  late final List<BoardState> _boardStateHistory;

  bool _isDragged = false;
  bool get isDragged => _isDragged;
  Completer<bool>? moveConfirmCompleter;
  Completer<bool>? promotetionCompleter;

  bool _isPromotion = false;
  bool get isPromotion => _isPromotion;

  bool _isInitialized = false;
  bool get isInitialized => _isInitialized;

  POVResult _result = POVResult.ongoing;
  POVResult get result => _result;

  bool _lockBoard = false;
  bool get lockBoard => _lockBoard;

  // <--- Settings enforcers --->
  late bool _confirmMovesSetting;
  bool get confirmMovesSetting => _confirmMovesSetting;
  late bool _autoPromote;
  late bool _showLegalMovesSetting;
  bool get showLegalMovesSetting => _showLegalMovesSetting;
  late PieceMovementType _pieceMovementTypeSetting;
  PieceMovementType get pieceMovementTypeSetting => _pieceMovementTypeSetting;

  late MoveAnimationSpeed _animationSpeed;
  MoveAnimationSpeed get animationSpeed => _animationSpeed;

  // <--- Settings handlers --->
  void _onConfirmMovesChanged() {
    _confirmMovesSetting = _settingsService.confirmMovesValue.value;
    notifyListeners();
  }

  void _onAutoPromoteChanged() {
    _autoPromote = _settingsService.autoPromoteValue.value;
    notifyListeners();
  }

  void _onShowLegalMovesChanged() {
    _showLegalMovesSetting = _settingsService.showLegalMovesValue.value;
    notifyListeners();
  }

  void _onMovementStyleChanged() {
    _pieceMovementTypeSetting =
        PieceMovementType.values[_settingsService.movementStyleValue.value];
    notifyListeners();
  }

  void _onAnimationSpeedChanged() {
    _animationSpeed =
        MoveAnimationSpeed.values[_settingsService.animationSpeedValue.value];
    notifyListeners();
  }

  ChessBoardViewmodel(
    this._settingsService,
    this._matchManagerService,
    this._sessionService,
  );

  // <===== Initialize ChessBoard ====>
  Future<void> initializeChessBoard() async {
    if (_isInitialized) return;

    _confirmMovesSetting = _settingsService.confirmMovesValue.value;
    _showLegalMovesSetting = _settingsService.showLegalMovesValue.value;
    _pieceMovementTypeSetting =
        PieceMovementType.values[_settingsService.movementStyleValue.value];
    _animationSpeed =
        MoveAnimationSpeed.values[_settingsService.animationSpeedValue.value];
    _autoPromote = _settingsService.autoPromoteValue.value;

    _settingsService.confirmMovesValue.addListener(_onConfirmMovesChanged);
    _settingsService.autoPromoteValue.addListener(_onAutoPromoteChanged);
    _settingsService.showLegalMovesValue.addListener(_onShowLegalMovesChanged);
    _settingsService.movementStyleValue.addListener(_onMovementStyleChanged);
    _settingsService.animationSpeedValue.addListener(_onAnimationSpeedChanged);

    _boardStateHistory = [];

    await _parseFEN();

    if (_matchManagerService.isOnlineMatch) {
      _matchManagerService.matchStarted.addListener(_onMatchStart);
      _matchManagerService.remoteState.addListener(_onRemoteState);
      _opponentMoveSubscription = _sessionService.opponentMoveStream.listen((
        remote,
      ) async {
        final (:from, :to, :promotion) = remote;
        final MoveModel move = promotion == null
            ? _moveManager.getMove(from, to)
            : _moveManager.getPromotionMove(from, to, promotion);
        await _makeMove(move);
      });
    }
    _redoSignalSubscription = _matchManagerService.redoSignalStream.listen((
      newState,
    ) async {
      await _unMakeMove(newState);
    });

    _matchManagerService.resultNotifier.addListener(_onMatchEnd);

    _isInitialized = true;
    await _startTurn();
  }

  void _onMatchStart() {
    _lockBoard = !_matchManagerService.isPlayerOneTurn();
    notifyListeners();
  }

  Future<void> _onRemoteState() async {
    final state = _matchManagerService.remoteState.value;
    if (state == null) return;

    _lockBoard = true;
    _cancelPendingMove(); // drop an unconfirmed move or promotion
    notifyListeners();

    await _matchManagerService.restore(state);
    await _parseFEN();

    final matchState = _matchManagerService.matchState;
    _boardState = _boardState.copyWith(
      preFrom: state.lastMove?.from,
      to: state.lastMove?.to,
      checkedKingSquare: matchState.isChecking
          ? await _engineBridge.getKingSquare(matchState.activeSide)
          : null,
    );
    _boardStateHistory.clear();
    _boardVersion++;

    await _startTurn();
    notifyListeners();
  }

  Future<void> _parseFEN() async {
    String fen = _matchManagerService.fen;
    await _engineBridge.loadFromFEN(fen);
    _playerOneSide = _matchManagerService.playerOneSide;
    Sides activeSide = _matchManagerService.matchState.activeSide;
    Map<String, PieceModel> pieceList =
        _matchManagerService.fenHelper.pieceList;
    _boardState = BoardState(activeSide: activeSide, pieceList: pieceList);

    for (final piece in _boardState.pieceList.values) {
      _boardState.pieceKeys[piece.index] = piece.key;
    }
  }
  // <===== End Initialization =====>

  // |==================================================|

  // <===== Turn Cycle Logic =====>
  Future<void> _startTurn({bool isUnMake = false}) async {
    if (!isUnMake) {
      _boardStateHistory.add(_boardState);
      _matchManagerService.pushMatchStateHistory();
    }

    if (_matchManagerService.isOnlineMatch) {
      _lockBoard =
          _endedOnline ||
          !_matchManagerService.matchStarted.value ||
          !_matchManagerService.isPlayerOneTurn();
      notifyListeners();
    }

    if (_matchManagerService.botEnabled &&
        _matchManagerService.isPlayerTwoTurn()) {
      await _startBotBehavior();
      return;
    }

    await _getMoves();
  }

  Future<void> _makeMove(MoveModel move) async {
    String pieceToMoveKey = _boardState.pieceKeys[move.from];
    PieceModel? pieceToMove = _boardState.pieceList[pieceToMoveKey];
    int fromSquare = move.from;
    int toSquare = move.to;
    MoveFlags flag = move.moveFlag;

    if (pieceToMove == null) return;

    switch (flag) {
      case MoveFlags.doublePawnPush:
        _matchManagerService.setEnPassantTarget(toSquare);
      case (MoveFlags.promotion || MoveFlags.promotionCapture):
        if (!_matchManagerService.botEnabled && !_isRemoteTurn) {
          _boardState = _boardState.copyWith(
            isPromotion: true,
            promoteSquareIndex: toSquare,
          );
          if (!_autoPromote && !_confirmMovesSetting) {
            _openPromotionOverlay();
          }
        } else {
          if (_isRemoteTurn || _matchManagerService.isPlayerTwoTurn()) {
            PieceTypes? piecePromotedTo = move.piecePromotedTo;
            _botPromotePiece(fromSquare, piecePromotedTo);
          }
        }
        if (flag == MoveFlags.promotionCapture) continue capture;
      capture:
      case MoveFlags.capture:
        _capturePiece(toSquare);
      case MoveFlags.enPassant:
        _enPasssantCapture();
      case (MoveFlags.kingCastle || MoveFlags.queenCastle):
        _castling(flag);
      default:
        _matchManagerService.setEnPassantTarget(null);
    }
    _movePiece(pieceToMoveKey, fromSquare, toSquare);
    _audioController.playSoundEffect(_getSound(move.moveFlag));

    _deSelectPiece();
    notifyListeners();

    if (_confirmMovesSetting && !_isRemoteTurn) {
      if (!_isDragged) {
        await Future.delayed(Duration(milliseconds: _animationSpeed.value));
        notifyListeners();
      }

      moveConfirmCompleter = Completer<bool>();
      if (_endedOnline) moveConfirmCompleter!.complete(false);
      final bool isConfirmed = await moveConfirmCompleter!.future;
      moveConfirmCompleter = null; // Clean up

      if (!isConfirmed) {
        _boardState = _rollbackState!;
        _rollbackState = null;
        notifyListeners();
        return;
      }
      notifyListeners();
    }

    if (_boardState.isPromotion) {
      if (!_autoPromote) {
        if (_confirmMovesSetting) {
          _openPromotionOverlay();
        }
        return;
      } else {
        await promotePiece();
        return;
      }
    }

    _sendIfOnline(move);
    _engineBridge.makeMove(move.index);
    await _endTurn(pieceToMove.type, move);
  }

  void _sendIfOnline(MoveModel move) {
    if (_matchManagerService.isOnlineMatch &&
        _matchManagerService.isPlayerOneTurn()) {
      _sessionService.makeMove(move);
    }
  }

  Future<void> _unMakeMove(int loopCount) async {
    _boardStateHistory.removeLast();
    _boardState = _boardStateHistory.last;

    if (loopCount <= 1) {
      await _startTurn(isUnMake: true);
    }

    notifyListeners();
  }

  // Move a piece to a new square
  void _movePiece(String pieceKey, int from, int to) {
    final List<String> newPieceKeys = List<String>.from(_boardState.pieceKeys);
    newPieceKeys[from] = "";
    newPieceKeys[to] = pieceKey;
    PieceModel newPieceModel = _boardState.pieceList[pieceKey]!.copyWith(
      index: to,
    );

    _boardState = _boardState.copyWith(
      preFrom: from,
      to: to,
      pieceKeys: newPieceKeys,
      pieceList: {..._boardState.pieceList, pieceKey: newPieceModel},
    );
  }

  void _capturePiece(int squareIndex) {
    String capturedPieceKey = _boardState.pieceKeys[squareIndex];
    PieceModel capturedPiece = _boardState.pieceList[capturedPieceKey]!;
    PieceModel newPieceModel = capturedPiece.copyWith(isCaptured: true);
    _boardState = _boardState.copyWith(
      pieceList: {..._boardState.pieceList, capturedPieceKey: newPieceModel},
    );
    _matchManagerService.updatePieceCaptured(newPieceModel.type);
  }

  // EnPassant
  void _enPasssantCapture() {
    Squares? enPassantSquare = _matchManagerService.matchState.enPassantSquare;
    if (enPassantSquare == null) return;

    int squareIndex = enPassantSquare.index;
    _capturePiece(squareIndex);
    final List<String> newPieceKeys = List<String>.from(_boardState.pieceKeys);
    newPieceKeys[squareIndex] = "";

    _boardState = _boardState.copyWith(pieceKeys: newPieceKeys);
  }

  // Castling
  void _castling(MoveFlags flag) {
    Sides sideToMove = _matchManagerService.matchState.activeSide;
    int rookMoveFrom, rookMoveTo;
    String rookKey;
    if (flag == MoveFlags.kingCastle) {
      rookMoveFrom = sideToMove == Sides.white ? 7 : 63;
      rookMoveTo = sideToMove == Sides.white ? 5 : 61;
    } else {
      rookMoveFrom = sideToMove == Sides.white ? 0 : 56;
      rookMoveTo = sideToMove == Sides.white ? 3 : 59;
    }
    rookKey = _boardState.pieceKeys[rookMoveFrom];
    _movePiece(rookKey, rookMoveFrom, rookMoveTo);
  }

  Future<void> _endTurn(
    PieceTypes movedPiece,
    MoveModel move, {
    PieceTypes capturedPiece = PieceTypes.pieceType_NB,
  }) async {
    _matchManagerService.getAlgebraicNotation(movedPiece, move);
    _matchManagerService.updateHalfMoveClock(movedPiece, move.moveFlag);
    _matchManagerService.updatePieceCaptured(capturedPiece);
    await _matchManagerService.switchSide();

    final checkedKingSquare = _matchManagerService.matchState.isChecking
        ? await _engineBridge.getKingSquare(
            _matchManagerService.matchState.activeSide,
          )
        : null;
    _boardState = _boardState.copyWith(
      activeSide: _matchManagerService.matchState.activeSide,
      checkedKingSquare: checkedKingSquare,
    );

    await _startTurn();
  }

  // <===== End Of Turn Cycle Logic =====>

  // |==================================================|

  // <===== Player Interactions Handling Logic =====>

  void onSquareTapped(int index) async {
    if (!_conditionCheck(index)) {
      notifyListeners();
      return;
    }

    int? from = _boardState.from;
    int? to = _boardState.to;
    if (from == null || to == null) return;

    MoveModel move = _moveManager.getMove(from, to);

    await _makeMove(move);
  }

  void draggingStart() {
    _isDragged = true;
    notifyListeners();
  }

  void draggingEnd() {
    _isDragged = false;
    notifyListeners();
  }

  Future<void> _openPromotionOverlay() async {
    _boardState = _boardState.copyWith(
      isPromotion: true,
      promoteSquareIndex: _boardState.to,
    );

    _isPromotion = true;

    notifyListeners();
  }

  Future<void> promotePiece({
    PieceTypes piecePromotedTo = PieceTypes.queen,
  }) async {
    if (_endedOnline) return;
    int? squareIndex = _boardState.promoteSquareIndex;
    if (squareIndex == null) return;

    MoveModel move = _moveManager.getPromotionMove(
      _boardState.preFrom!,
      squareIndex,
      piecePromotedTo,
    );
    String key = _boardState.pieceKeys[squareIndex];
    PieceModel? pieceToBePromoted = _boardState.pieceList[key];
    if (pieceToBePromoted == null) return;

    PieceModel newPieceModel = pieceToBePromoted.copyWith(
      type: piecePromotedTo,
    );
    _boardState = _boardState.copyWith(
      pieceList: {..._boardState.pieceList, key: newPieceModel},
      isPromotion: false,
    );
    _isPromotion = false;

    notifyListeners();

    _sendIfOnline(move);
    _engineBridge.makeMove(move.index);
    await _endTurn(PieceTypes.pawn, move);
  }
  // <===== End Of User Interaction Logic =====>

  // |==================================================|

  // <===== Chess Bot Behaviors Logic =====>
  Future<void> _startBotBehavior() async {
    MoveModel bestMove = await _engineBridge.getBestMove(6);
    await _makeMove(bestMove);
  }

  void _botPromotePiece(int from, PieceTypes? piecePromotedTo) {
    String pieceKey = _boardState.pieceKeys[from];
    PieceModel? pieceToBePromoted = _boardState.pieceList[pieceKey];

    if (pieceToBePromoted == null) return;

    PieceModel newPieceModel = pieceToBePromoted.copyWith(
      type: piecePromotedTo,
    );
    _boardState = _boardState.copyWith(
      pieceList: {..._boardState.pieceList, pieceKey: newPieceModel},
    );
  }
  // <===== End of Chess Bot Behaviors Logic =====>

  // |==================================================|

  // <===== Helper Methods =====>
  bool _conditionCheck(int index) {
    // Checking and gather all necessary information if not any.
    String key = _boardState.pieceKeys[index];

    // If no piece key is selected
    if (_boardState.selectedPieceKey == null) {
      // If the square clicked on has no piece
      if (key == "") return false;

      if (_boardState.pieceList[key]!.color !=
          _matchManagerService.matchState.activeSide) {
        // The piece not belong to current side to move
        return false;
      }
      // Select a piece key
      _selectPiece(index);
      return false;
    } else {
      // If the second clicked square is the same as the first one and not belong to moveList
      if (_boardState.pieceKeys[index] == _boardState.selectedPieceKey ||
          !_boardState.moveList.contains(index)) {
        _deSelectPiece();
        return false;
      }
    }

    _boardState = _boardState.copyWith(to: index);
    return true;
  }

  void _selectPiece(int squareIndex) {
    if (_confirmMovesSetting) {
      _rollbackState = _boardState;
    }
    // Select piece
    _boardState = _boardState.copyWith(
      selectedPieceKey: _boardState.pieceKeys[squareIndex],
      from: squareIndex,
    );

    // Populate moveList
    _getLegalMoves(squareIndex);
  }

  void _deSelectPiece() {
    // Deselect piece and clear moveList
    _boardState = _boardState.copyWith(
      selectedPieceKey: null,
      from: null,
      moveList: [],
    );
  }

  Future<void> _getMoves() async {
    final List<MoveModel> legalMoves = await _engineBridge.getLegalMoves();
    if (legalMoves.isEmpty) {
      _matchManagerService.noLegalMoveToMake();
      return;
    }
    _moveManager.populateMoveMap(legalMoves);
  }

  void _getLegalMoves(int selectedPieceIndex) {
    // Populate moveList with moves based on selected piece index

    _boardState = _boardState.copyWith(
      moveList: _moveManager.getMovesOfPiece(selectedPieceIndex),
    );
  }

  SoundFXs _getSound(MoveFlags f) {
    if (f == MoveFlags.capture || f == MoveFlags.enPassant) {
      return SoundFXs.capturePiece;
    }
    if (f == MoveFlags.kingCastle || f == MoveFlags.queenCastle) {
      return SoundFXs.castling;
    }
    return SoundFXs.movePiece;
  }

  void _onMatchEnd() {
    final result = _matchManagerService.resultNotifier.value;
    if (result == null) return;
    _result = result.resultPOV;
    if (_endedOnline) _cancelPendingMove();
    notifyListeners();
  }

  void _cancelPendingMove() {
    final completer = moveConfirmCompleter;
    if (completer != null) {
      if (!completer.isCompleted) completer.complete(false);
    } else if (_isPromotion) {
      _boardState = _boardStateHistory.last;
      _isPromotion = false;
    }
  }

  @override
  void dispose() {
    _settingsService.autoPromoteValue.removeListener(_onAutoPromoteChanged);
    _settingsService.confirmMovesValue.removeListener(_onConfirmMovesChanged);
    _settingsService.showLegalMovesValue.removeListener(
      _onShowLegalMovesChanged,
    );
    _settingsService.movementStyleValue.removeListener(_onMovementStyleChanged);
    _settingsService.animationSpeedValue.removeListener(
      _onAnimationSpeedChanged,
    );
    _opponentMoveSubscription?.cancel();
    _redoSignalSubscription.cancel();
    _matchManagerService.matchStarted.removeListener(_onMatchStart);
    _matchManagerService.remoteState.removeListener(_onRemoteState);
    _matchManagerService.resultNotifier.removeListener(_onMatchEnd);
    super.dispose();
  }
}
