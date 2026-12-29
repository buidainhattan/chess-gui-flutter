import 'package:chess_app/core/services/session_service.dart';
import 'package:chess_app/core/services/settings_service.dart';
import 'package:chess_app/core/services/match_manager_service.dart';
import 'package:chess_app/features/chess_board/viewmodel/chess_board_viewmodel.dart';
import 'package:chess_app/features/match/view/match.dart';
import 'package:chess_app/features/match/viewmodel/match_viewmodel.dart';
import 'package:chess_app/features/match/viewmodel/timer_viewmodel.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

class Loading extends StatefulWidget {
  final bool enableBot;
  final String fen;

  const Loading({super.key, this.enableBot = false, this.fen = ""});

  @override
  State<Loading> createState() => _LoadingState();
}

class _LoadingState extends State<Loading> {
  late final Future<_InitializedData> _initAll;
  late final bool _isOnlineMatch;

  @override
  void initState() {
    super.initState();
    final SessionService sessionService = context.read<SessionService>();
    final SettingsService settingsService = context.read<SettingsService>();
    _isOnlineMatch = sessionService.isOnline;
    _initAll = _initializeAll(sessionService, settingsService);
  }

  Future<_InitializedData> _initializeAll(
    SessionService sessionService,
    SettingsService settingsService,
  ) async {
    final MatchManagerService matchManagerService = MatchManagerService(
      sessionService,
    );
    matchManagerService.initialSet(
      widget.fen,
      sessionService.playerSide,
      widget.enableBot,
    );
    final chessBoardViewmodel = ChessBoardViewmodel(
      settingsService,
      matchManagerService,
      sessionService,
    );
    final matchViewmodel = MatchViewmodel(settingsService, matchManagerService);
    final timerViewmodel = TimerViewmodel(matchManagerService);

    await chessBoardViewmodel.initializeChessBoard();

    timerViewmodel.setAndStartTimer(setting: sessionService.timeSetting);
    matchManagerService.listenForRemoteEnd();
    if (_isOnlineMatch) sessionService.sendMatchReady();

    return _InitializedData(
      matchManagerService: matchManagerService,
      chessBoardViewmodel: chessBoardViewmodel,
      matchViewmodel: matchViewmodel,
      timerViewmodel: timerViewmodel,
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _initAll,
      builder: (context, asyncSnapshot) {
        if (asyncSnapshot.connectionState == ConnectionState.waiting) {
          return Center(child: CircularProgressIndicator());
        }
        if (asyncSnapshot.hasData) {
          final data = asyncSnapshot.data!;

          return MultiProvider(
            providers: [
              Provider<MatchManagerService>(
                create: (_) => data.matchManagerService,
                dispose: (_, service) {
                  if (!_isOnlineMatch) service.dispose();
                },
              ),
              ChangeNotifierProvider.value(value: data.chessBoardViewmodel),
              ChangeNotifierProvider.value(value: data.matchViewmodel),
              ChangeNotifierProvider.value(value: data.timerViewmodel),
            ],
            child: Match(),
          );
        }

        return Center(child: Text('${asyncSnapshot.error}'));
      },
    );
  }

  @override
  void dispose() {
    if (_isOnlineMatch) {
      _initAll.then((data) {
        data.timerViewmodel.dispose();
        data.matchViewmodel.dispose();
        data.chessBoardViewmodel.dispose();
        data.matchManagerService.dispose();
      });
    }
    super.dispose();
  }
}

class _InitializedData {
  final MatchManagerService matchManagerService;
  final ChessBoardViewmodel chessBoardViewmodel;
  final MatchViewmodel matchViewmodel;
  final TimerViewmodel timerViewmodel;

  _InitializedData({
    required this.matchManagerService,
    required this.chessBoardViewmodel,
    required this.matchViewmodel,
    required this.timerViewmodel,
  });
}
