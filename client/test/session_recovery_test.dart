import 'dart:async';
import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:twentysixx_client/models.dart';
import 'package:twentysixx_client/screens/home_screen.dart';
import 'package:twentysixx_client/services/api_client.dart';
import 'package:twentysixx_client/services/tunnel_controller.dart';

class _Tunnel extends TunnelController {
  @override
  Future<void> initialize() async {}
}

class _Accounts extends ApiClient {
  _Accounts({this.failRestore = false, this.member = true});
  bool failRestore;
  final bool member;
  int restores = 0;
  @override
  Future<bool> restoreSession() async {
    restores++;
    if (failRestore) throw const ApiException('恢复账号 [API-SESSION-RESTORE]请求超时');
    if (!member) return false;
    account = const Account(
      id: '1',
      email: 'member@example.test',
      status: 'active',
      planTier: 'standard',
    );
    return true;
  }

  @override
  Future<List<VpnPlan>> availablePlans() async => [];
  @override
  Future<List<Device>> devices() async => [
    const Device(
      id: 'pc',
      label: 'Test PC',
      platform: 'windows',
      createdAt: null,
    ),
  ];
  @override
  Future<String?> localDeviceId() async => 'pc';
  @override
  Future<void> rememberLocalDevice(String id) async {}
  @override
  Future<void> syncDeviceSystem(String deviceId) async {}
  @override
  Future<List<VpnNode>> loadNodes({String? deviceId}) async => [];
}

class _LeasedAccount extends _Accounts {
  final calls = <String>[];
  final reservation = Completer<void>();
  final release = Completer<void>();
  bool authorized = false;
  Duration get leaseDuration => const Duration(seconds: 90);

  @override
  Future<List<VpnNode>> loadNodes({String? deviceId}) async {
    calls.add('nodes');
    connectionLeases = regionalLeases = true;
    return [
      VpnNode(
        id: 'hk',
        code: 'hk',
        name: 'HK',
        region: 'HK',
        status: 'online',
        endpointId: 'endpoint',
        protocol: 'hysteria2',
        host: 'example.test',
        port: 443,
        transport: 'udp',
        connectable: authorized,
        credentialStatus: authorized ? 'active' : 'pending',
      ),
    ];
  }

  @override
  Future<ConnectionLease> reserveConnection(
    String deviceId, {
    String? token,
    String? region,
  }) async {
    calls.add('reserve $region');
    await reservation.future;
    authorized = true;
    return ConnectionLease(
      deviceId,
      'fixture',
      leaseDuration,
      endpointId: 'endpoint',
    );
  }

  @override
  Future<void> releaseConnection(ConnectionLease lease) async {
    calls.add('release');
    await release.future;
    authorized = false;
  }
}

class _TestTunnel extends _Tunnel {
  final events = StreamController<TunnelSnapshot>.broadcast();
  @override
  TunnelSnapshot current = const TunnelSnapshot(TunnelState.disconnected);
  @override
  Stream<TunnelSnapshot> get changes => events.stream;
  final stopped = Completer<void>();
  @override
  Future<void> connect(VpnNode node) async {
    expect(node.endpointId, 'endpoint');
    events.add(current = const TunnelSnapshot(TunnelState.connected));
  }

  @override
  Future<void> disconnect() async {
    events.add(current = const TunnelSnapshot(TunnelState.disconnecting));
    await stopped.future;
    events.add(current = const TunnelSnapshot(TunnelState.disconnected));
  }
}

class _WindowsTunnel extends _TestTunnel {
  @override
  bool get usesWindowsWorker => true;
  bool workerAlive = false;
  @override
  bool get hasWindowsWorker => workerAlive;

  @override
  Future<void> connect(VpnNode node) async {
    expect(workerAlive, isFalse, reason: 'old worker must exit before restart');
    workerAlive = true;
    await super.connect(node);
  }

  @override
  Future<void> disconnect() async {
    workerAlive = false;
    await super.disconnect();
  }

  void fail({bool stillRunning = false}) {
    workerAlive = stillRunning;
    events.add(current = const TunnelSnapshot(TunnelState.error));
  }
}

class _WindowsAccount extends _LeasedAccount {
  bool offline = false;
  int generation = 0;
  final renewals = <String>[];
  final released = <String>[];
  Completer<void>? heartbeat;
  ApiException? conflict;
  int attempts = 0;

  @override
  Future<ConnectionLease> reserveConnection(
    String deviceId, {
    String? token,
    String? region,
  }) async {
    if (token != null) {
      renewals.add(token);
      await heartbeat?.future;
    } else {
      attempts++;
      if (conflict case final error?) {
        conflict = null;
        throw error;
      }
    }
    if (offline) throw const ApiException('offline');
    authorized = true;
    return ConnectionLease(
      deviceId,
      token ?? 'lease-${++generation}',
      leaseDuration,
      endpointId: 'endpoint',
    );
  }

  @override
  Future<void> releaseConnection(ConnectionLease lease) async {
    released.add(lease.token);
    if (offline) throw const ApiException('offline');
    await release.future;
    if (lease.token == 'lease-$generation') authorized = false;
  }
}

void main() {
  group('Windows reconnect', () {
    late _WindowsAccount api;
    late _WindowsTunnel tunnel;

    Future<void> start(WidgetTester tester, {bool holdRelease = false}) async {
      api = _WindowsAccount();
      if (!holdRelease) api.release.complete();
      tunnel = _WindowsTunnel()..stopped.complete();
      addTearDown(tunnel.events.close);
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(api: api, tunnel: tunnel),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接 VPN'));
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
    }

    testWidgets('exit releases the slot and stops heartbeats', (tester) async {
      await start(tester);
      tunnel.fail();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 31));
      expect(api.renewals, isEmpty);
      expect(api.released, ['lease-1']);
      await tester.tap(find.text('连接 VPN'));
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
      expect(api.generation, 2);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('standby wall time expires the lease even when timers pause', (
      tester,
    ) async {
      var wall = DateTime.utc(2026, 12, 16);
      await withClock(Clock(() => wall), () async {
        await start(tester);
        wall = wall.add(const Duration(minutes: 4));
        await tester.pump(const Duration(seconds: 4));
        await tester.pumpAndSettle();
        expect(tunnel.workerAlive, isFalse);
        expect(find.text('未连接'), findsOneWidget);
        expect(api.renewals, isEmpty);
        await tester.tap(find.text('连接 VPN'));
        await tester.pumpAndSettle();
        expect(find.text('已连接'), findsOneWidget);
        expect(api.generation, 2);
        await tester.pumpWidget(const SizedBox());
      });
    });

    testWidgets('brief offline period and recovery keep the same live lease', (
      tester,
    ) async {
      await start(tester);
      api.offline = true;
      await tester.pump(const Duration(seconds: 31));
      api.offline = false;
      await tester.pump(const Duration(seconds: 6));
      expect(api.renewals, ['lease-1', 'lease-1']);
      expect(api.released, isEmpty);
      expect(find.text('已连接'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    for (final code in [
      'connection_releasing',
      'device_already_connected',
      'connection_limit_reached',
    ]) {
      testWidgets('reconnect treats $code according to the affected device', (
        tester,
      ) async {
        await start(tester);
        await tester.tap(find.text('断开连接'));
        await tester.pumpAndSettle();
        api.conflict = ApiException('limit', statusCode: 409, code: code);
        await tester.tap(find.text('连接 VPN'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        if (code == 'connection_limit_reached') {
          expect(api.attempts, 2);
          expect(find.text('limit'), findsOneWidget);
          expect(tunnel.workerAlive, isFalse);
        } else {
          expect(api.attempts, 3);
          expect(find.text('已连接'), findsOneWidget);
        }
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('a lost release reply cannot block or clear the next lease', (
      tester,
    ) async {
      await start(tester, holdRelease: true);
      await tester.tap(find.text('断开连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接 VPN'));
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
      api.release.complete();
      await tester.pump(const Duration(seconds: 31));
      expect(api.released, ['lease-1']);
      expect(api.renewals, ['lease-2']);
      expect(api.authorized, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets(
      'delayed heartbeat after sleep cannot resurrect the expired lease',
      (tester) async {
        await start(tester);
        api.heartbeat = Completer<void>();
        await tester.pump(const Duration(seconds: 31));
        await tester.pump(const Duration(seconds: 65));
        await tester.pumpAndSettle();
        expect(find.text('未连接'), findsOneWidget);
        await tester.tap(find.text('连接 VPN'));
        await tester.pumpAndSettle();
        api.heartbeat!.complete();
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 31));
        expect(api.renewals, ['lease-1', 'lease-2']);
        expect(find.text('已连接'), findsOneWidget);
        expect(find.textContaining('名额已失效'), findsNothing);
        await tester.pumpWidget(const SizedBox());
      },
    );

    testWidgets('retry cleans up a residual worker first', (tester) async {
      await start(tester);
      tunnel.fail(stillRunning: true);
      await tester.pumpAndSettle();
      expect(api.released, isEmpty);
      await tester.tap(find.text('连接 VPN'));
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
      expect(api.released, ['lease-1']);
      expect(api.generation, 2);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets(
    'connect fetches the assigned profile immediately and disconnect waits only for the tunnel',
    (tester) async {
      final api = _LeasedAccount();
      final tunnel = _TestTunnel();
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(api: api, tunnel: tunnel),
        ),
      );
      await tester.pumpAndSettle();
      expect(api.calls, ['nodes']);
      await tester.tap(find.text('连接 VPN'));
      await tester.pump();
      expect(find.text('正在准备连接'), findsWidgets);
      expect(api.calls, ['nodes', 'reserve HK']);
      api.reservation.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('已连接'), findsOneWidget);
      expect(api.calls, ['nodes', 'reserve HK', 'nodes']);
      await tester.tap(find.text('断开连接'));
      await tester.pump();
      expect(find.text('正在断开'), findsWidgets);
      expect(api.calls.contains('release'), isFalse);
      tunnel.stopped.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('未连接'), findsOneWidget);
      expect(api.calls.where((c) => c == 'release'), hasLength(1));
      await tester.tap(find.text('连接 VPN'));
      await tester.pump();
      expect(api.calls.last, 'release');
      api.release.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('已连接'), findsOneWidget);
      expect(api.calls, [
        'nodes',
        'reserve HK',
        'nodes',
        'release',
        'reserve HK',
        'nodes',
      ]);
      await tester.pumpWidget(const SizedBox());
      await tunnel.events.close();
    },
  );

  testWidgets(
    'a returning member can recover after an offline launch without starting a trial',
    (tester) async {
      final api = _Accounts(failRestore: true);
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(api: api, tunnel: _Tunnel()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('API-SESSION-RESTORE'), findsOneWidget);
      await tester.tap(find.text('重试恢复账号'));
      await tester.pumpAndSettle();
      expect(api.restores, 2);
      api.failRestore = false;
      await tester.tap(find.byTooltip('刷新'));
      await tester.pumpAndSettle();
      expect(api.restores, 3);
      expect(find.text('连接 VPN'), findsOneWidget);
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      expect(find.text('member@example.test'), findsOneWidget);
      expect(find.textContaining('游客识别码'), findsNothing);
    },
  );

  testWidgets(
    'tapping connect while signed out opens registration with a login alternative',
    (tester) async {
      final api = _Accounts(member: false);
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(api: api, tunnel: _Tunnel()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('连接 VPN'), findsOneWidget);
      await tester.tap(find.text('我的'));
      await tester.pumpAndSettle();
      expect(find.text('尚未登录'), findsOneWidget);
      expect(find.textContaining('识别码'), findsNothing);
      await tester.tap(find.text('连接'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接 VPN'));
      await tester.pumpAndSettle();
      expect(find.text('注册账户'), findsOneWidget);
      await tester.ensureVisible(find.text('已有账号，返回登录'));
      await tester.tap(find.text('已有账号，返回登录'));
      await tester.pumpAndSettle();
      expect(find.text('登录账户'), findsOneWidget);
    },
  );

  testWidgets(
    'registered trial resumes the original connection and stops at expiry',
    (tester) async {
      final api = _NewMember();
      final tunnel = _TestTunnel()..stopped.complete();
      await tester.pumpWidget(
        MaterialApp(
          home: HomeScreen(api: api, tunnel: tunnel),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('连接 VPN'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'new@example.test');
      await tester.enterText(
        find.byType(TextField).last,
        'a-valid-test-password',
      );
      await tester.ensureVisible(find.text('注册账户'));
      await tester.tap(find.text('注册账户'));
      await tester.pumpAndSettle();
      expect(find.text('已连接'), findsOneWidget);
      expect(find.text('15 分钟试用'), findsOneWidget);
      await tester.pump(const Duration(minutes: 14));
      expect(find.text('已连接'), findsOneWidget);
      await tester.pump(const Duration(minutes: 1));
      await tester.pump();
      expect(find.text('未连接'), findsOneWidget);
      expect(api.calls.where((c) => c == 'release'), hasLength(1));
      expect(find.text('开通会员'), findsOneWidget);
      expect(find.textContaining('试用已结束'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tunnel.events.close();
    },
  );
}

class _NewMember extends _LeasedAccount {
  _NewMember() {
    reservation.complete();
    release.complete();
  }

  @override
  Duration get leaseDuration => const Duration(hours: 1);

  @override
  Future<bool> restoreSession() async => false;

  @override
  Future<Account> register(String email, String password) async =>
      account = Account(
        id: 'new',
        email: email,
        status: 'active',
        planTier: 'standard',
        planCode: 'trial-15m',
        subscriptionEndsAt: DateTime.now().add(const Duration(minutes: 15)),
      );
}
