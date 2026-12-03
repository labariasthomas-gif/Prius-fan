
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

// ---------- REGLAGES ----------
const cmdPrefix = '3081000';

const thresholds = [18.0, 23.0, 32.0, 38.0];
const autoSpeeds = [3, 4, 5, 6];

const hyst = 3.0;

const defaultHost = '192.168.0.10';
const defaultPort = '35000';

const reconnectDelay = Duration(seconds: 2);
const pollDelay = Duration(milliseconds: 500);
const ecuWatchdogDelay = Duration(milliseconds: 250);
const ecuTimeout = Duration(seconds: 5);

// ---------- APPLICATION ----------
void main() {
  runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(useMaterial3: true),
    home: const Home(),
  ));
}

// ---------- CLIENT ELM327 WIFI ----------
class Elm {
  Socket? _s;
  final _buf = StringBuffer();
  Completer<String>? _c;

  bool get ok => _s != null;

  void _failPending(String message) {
    final c = _c;
    _c = null;

    if (c != null && !c.isCompleted) {
      c.completeError(message);
    }
  }

  Future<void> connect(String host, int port) async {
    close();

    final s = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 5),
    );

    _s = s;

    s.listen(
      (d) {
        _buf.write(String.fromCharCodes(d));

        if (_buf.toString().contains('>')) {
          final r = _buf.toString();
          _buf.clear();

          final c = _c;
          _c = null;

          if (c != null && !c.isCompleted) {
            c.complete(r);
          }
        }
      },
      onError: (_) {
        _failPending('Erreur socket');
        _s = null;
      },
      onDone: () {
        _failPending('Connexion fermée');
        _s = null;
      },
      cancelOnError: true,
    );
  }

  Future<String> send(String cmd, {int ms = 1500}) async {
    final s = _s;

    if (s == null) {
      throw 'Non connecté';
    }

    _buf.clear();

    final c = Completer<String>();
    _c = c;

    s.write('$cmd\r');

    return c.future.timeout(
      Duration(milliseconds: ms),
      onTimeout: () {
        if (identical(_c, c)) {
          _c = null;
        }
        return 'TIMEOUT';
      },
    ).then((r) => r.replaceAll('>', '').trim());
  }

  void close() {
    _failPending('Connexion fermée');
    _s?.destroy();
    _s = null;
    _buf.clear();
  }
}

// ---------- DECRYPTAGE DES DONNEES ----------
List<int>? parse(String r) {
  final bytes = <int>[];

  for (var line in r.split(RegExp(r'[\r\n]+'))) {
    line = line.trim().toUpperCase();

    if (line.isEmpty) continue;

    final m = RegExp(r'^[0-9A-F]:(.*)$').firstMatch(line);

    if (m != null) {
      line = m.group(1)!;
    } else if (RegExp(r'^[0-9A-F]{3}$').hasMatch(line)) {
      continue;
    }

    final h = line.replaceAll(' ', '');

    if (!RegExp(r'^([0-9A-F]{2})+$').hasMatch(h)) {
      continue;
    }

    for (var i = 0; i < h.length; i += 2) {
      bytes.add(
        int.parse(h.substring(i, i + 2), radix: 16),
      );
    }
  }

  for (var i = 0; i < bytes.length - 1; i++) {
    if (bytes[i] == 0x61 && bytes[i + 1] == 0xCF) {
      return bytes.sublist(i + 2);
    }
  }

  return null;
}

// ---------- CALCUL TEMPERATURE ----------
double temp(List<int> d, int i) {
  return (d[i] * 256 + d[i + 1]) / 100 - 327.68;
}

// ---------- GESTION AUTOMATIQUE ----------
int autoLevel(double t, int cur) {
  var target = 0;

  for (var i = 0; i < thresholds.length; i++) {
    if (t >= thresholds[i]) {
      target = i + 1;
    }
  }

  if (target < cur) {
    final releaseThreshold = thresholds[cur - 1] - hyst;

    if (t >= releaseThreshold) {
      return cur;
    }

    return cur - 1;
  }

  return target;
}

// ---------- ECRAN PRINCIPAL ----------
class Home extends StatefulWidget {
  const Home({super.key});

  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final elm = Elm();

  final host = TextEditingController(text: defaultHost);
  final port = TextEditingController(text: defaultPort);

  Timer? loop;
  Timer? retryTimer;
  Timer? ecuWatchdog;

  bool ticking = false;
  bool active = false;
  bool connected = false;
  bool connecting = false;
  bool autoReconnect = true;
  bool shutdownTriggered = false;

  DateTime? lastValidEcuAt;

  int fails = 0;
  int level = 0;
  int manual = 0;
  int want = 0;

  String mode = 'auto';

  String status = 'Démarrage...';
  String raw = '';

  List<double?> t = [null, null, null];

  int? fan;
  double? volt;

  // ---------- DEMARRAGE AUTOMATIQUE ----------
  @override
  void initState() {
    super.initState();

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        connect(automatic: true);
      }
    });
  }

  // ---------- SURVEILLANCE ECU ----------
  void startEcuWatchdog() {
    // Ne jamais réinitialiser ce compteur
    // lors d'une simple reconnexion Wi-Fi.
    lastValidEcuAt ??= DateTime.now();

    ecuWatchdog?.cancel();

    ecuWatchdog = Timer.periodic(
      ecuWatchdogDelay,
      (_) {
        if (shutdownTriggered || !mounted) return;

        final last = lastValidEcuAt;

        if (last == null) return;

        final elapsed = DateTime.now().difference(last);

        if (elapsed >= ecuTimeout) {
          closeApplication();
        }
      },
    );
  }

  // ---------- FERMETURE AUTOMATIQUE ANDROID ----------
  Future<void> closeApplication() async {
    if (shutdownTriggered) return;

    shutdownTriggered = true;

    autoReconnect = false;

    retryTimer?.cancel();
    loop?.cancel();
    ecuWatchdog?.cancel();

    connected = false;
    connecting = false;
    active = false;
    ticking = false;
    want = 0;
    level = 0;

    status = 'ECU absent depuis 5 secondes - Fermeture...';

    elm.close();

    await WakelockPlus.disable();

    if (mounted) {
      setState(() {});
    }

    await Future.delayed(
      const Duration(milliseconds: 300),
    );

    // Ferme l'activité Android.
    SystemNavigator.pop();
  }

  // ---------- CONNEXION ----------
  Future<void> connect({bool automatic = false}) async {
    if (connecting || connected || shutdownTriggered) return;

    if (!automatic) {
      autoReconnect = true;
    }

    retryTimer?.cancel();
    connecting = true;

    if (mounted) {
      setState(() {
        status = 'Connexion à l’ELM327...';
      });
    }

    try {
      await elm.connect(
        host.text.trim(),
        int.parse(port.text.trim()),
      );

      final commands = [
        'ATZ',
        'ATE0',
        'ATL0',
        'ATS0',
        'ATH0',
        'ATSP6',
        'ATSH7E3',
        'ATST40',
      ];

      for (final c in commands) {
        final r = await elm.send(
          c,
          ms: c == 'ATZ' ? 3000 : 1500,
        );

        if (r == 'TIMEOUT' || r.isEmpty) {
          throw 'Pas de réponse à $c';
        }
      }

      if (!autoReconnect || !mounted || shutdownTriggered) {
        elm.close();
        return;
      }

      await WakelockPlus.enable();

      if (shutdownTriggered) {
        elm.close();
        return;
      }

      connected = true;
      fails = 0;
      level = 0;
      active = false;
      status = 'Connecté - Mode Auto';

      // Démarrage de la surveillance ECU.
      startEcuWatchdog();

      loop?.cancel();

      loop = Timer.periodic(pollDelay, (_) {
        tick();
      });

    } catch (e) {
      elm.close();
      connected = false;
      active = false;
      status = 'Connexion impossible : $e';

      if (autoReconnect && !shutdownTriggered) {
        scheduleReconnect();
      }
    } finally {
      connecting = false;

      if (mounted) {
        setState(() {});
      }
    }
  }

  // ---------- RECONNEXION AUTOMATIQUE ----------
  void scheduleReconnect() {
    retryTimer?.cancel();

    if (!autoReconnect || !mounted || shutdownTriggered) return;

    status = 'Nouvel essai dans 2 secondes...';

    if (mounted) setState(() {});

    retryTimer = Timer(reconnectDelay, () {
      if (mounted &&
          autoReconnect &&
          !connected &&
          !shutdownTriggered) {
        connect(automatic: true);
      }
    });
  }

  // ---------- PERTE DE CONNEXION ----------
  Future<void> handleConnectionLost() async {
    if (shutdownTriggered) return;

    loop?.cancel();

    connected = false;
    active = false;
    ticking = false;

    elm.close();

    await WakelockPlus.disable();

    if (autoReconnect && !shutdownTriggered) {
      scheduleReconnect();
    }

    if (mounted) setState(() {});
  }

  // ---------- DECONNEXION VOLONTAIRE ----------
  Future<void> disconnect() async {
    autoReconnect = false;

    retryTimer?.cancel();
    loop?.cancel();
    ecuWatchdog?.cancel();

    if (elm.ok && active) {
      try {
        await elm.send('${cmdPrefix}0', ms: 600);
      } catch (_) {}
    }

    active = false;
    connected = false;
    ticking = false;
    level = 0;
    want = 0;

    lastValidEcuAt = null;

    elm.close();

    await WakelockPlus.disable();

    status = 'Déconnecté';

    if (mounted) setState(() {});
  }

  // ---------- LECTURE ET PILOTAGE ----------
  Future<void> tick() async {
    if (ticking ||
        !elm.ok ||
        !connected ||
        shutdownTriggered) {
      return;
    }

    ticking = true;

    try {
      final r = await elm.send('21CF');

      if (shutdownTriggered) {
        ticking = false;
        return;
      }

      raw = r.replaceAll(RegExp(r'\s+'), ' ');

      final d = parse(r);
      var dataValid = false;

      if (d != null && d.length >= 16) {
        final temps = [
          temp(d, 10),
          temp(d, 12),
          temp(d, 14),
        ];

        if (temps.every(
          (v) => v.isFinite && v >= -40 && v <= 120,
        )) {
          t = temps;
          fan = d[8];
          volt = 0.2 * d[2] - 25.6;

          fails = 0;
          dataValid = true;
          status = 'OK';

          // Seule une réponse ECU valide
          // remet le compteur à zéro.
          lastValidEcuAt = DateTime.now();
        }
      }

      if (!dataValid) {
        fails++;

        if (fails >= 3) {
          status = 'Pas de données valides';
        }
      }

      final m = dataValid
          ? t.whereType<double>().reduce(
              (a, b) => a > b ? a : b,
            )
          : -999.0;

      final valid = dataValid && fails < 3;

      // ---------- MODE MANUEL ----------
      if (mode == 'manuel') {
        if (!valid) {
          want = 0;
        } else {
          want = (m >= 45.0 && manual < 6)
              ? 6
              : manual;
        }
      }

      // ---------- MODE AUTOMATIQUE ----------
      else if (mode == 'auto') {
        if (!valid) {
          want = 0;
          level = 0;
        } else {
          level = autoLevel(m, level);

          want = level == 0
              ? 0
              : autoSpeeds[level - 1];
        }
      }

      // ---------- MODE ECU ----------
      else {
        want = 0;
        level = 0;
      }

      if (mode != 'ecu' || active) {
        await elm.send('$cmdPrefix$want', ms: 600);

        if (shutdownTriggered) {
          ticking = false;
          return;
        }

        active = mode != 'ecu';
      }

    } catch (e) {
      status = 'Erreur : $e';

      if (!elm.ok) {
        ticking = false;
        await handleConnectionLost();
        return;
      }
    }

    ticking = false;

    if (mounted && !shutdownTriggered) {
      setState(() {});
    }
  }

  // ---------- COULEUR TEMPERATURE ----------
  Color tc(double v) {
    return v < thresholds[0]
        ? Colors.greenAccent
        : (v < thresholds.last
            ? Colors.amber
            : Colors.redAccent);
  }

  // ---------- AFFICHAGE SONDES ----------
  Widget tile(String label, double? v) {
    return Expanded(
      child: Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 14),
          child: Column(
            children: [
              Text(label),
              Text(
                v == null ? '--' : '${v.toStringAsFixed(1)}°',
                style: TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w700,
                  color: v == null ? null : tc(v),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---------- LED PILOTAGE APPLICATION ----------
  Widget poolingLed() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Container(
          width: 14,
          height: 14,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: active ? Colors.greenAccent : Colors.grey,
            boxShadow: active
                ? [
                    BoxShadow(
                      color: Colors.greenAccent.withOpacity(0.7),
                      blurRadius: 10,
                      spreadRadius: 2,
                    ),
                  ]
                : [],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          active
              ? 'PILOTAGE APPLICATION ACTIF'
              : 'PILOTAGE APPLICATION INACTIF',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: active ? Colors.greenAccent : Colors.grey,
          ),
        ),
      ],
    );
  }

  // ---------- FERMETURE ----------
  @override
  void dispose() {
    autoReconnect = false;

    retryTimer?.cancel();
    loop?.cancel();
    ecuWatchdog?.cancel();

    elm.close();

    host.dispose();
    port.dispose();

    WakelockPlus.disable();

    super.dispose();
  }

  // ---------- INTERFACE ----------
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Gestion ventilos by Toto'),
      ),

      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(12),
          children: [

            // Adresse ELM327
            Row(
              children: [
                Expanded(
                  flex: 3,
                  child: TextField(
                    controller: host,
                    enabled: !connected && !connecting,
                    decoration: const InputDecoration(
                      labelText: 'IP',
                    ),
                  ),
                ),

                const SizedBox(width: 8),

                Expanded(
                  child: TextField(
                    controller: port,
                    enabled: !connected && !connecting,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Port',
                    ),
                  ),
                ),
              ],
            ),

            const SizedBox(height: 8),

            // Connexion / Déconnexion
            FilledButton(
              onPressed: connecting
                  ? null
                  : (connected ? disconnect : () => connect()),
              child: Text(
                connecting
                    ? 'Connexion...'
                    : (connected ? 'Déconnecter' : 'Connecter'),
              ),
            ),

            // Statut
            Padding(
              padding: const EdgeInsets.all(6),
              child: Text(
                status,
                textAlign: TextAlign.center,
              ),
            ),

            // LED PILOTAGE
            poolingLed(),

            const SizedBox(height: 10),

            // Températures
            Row(
              children: [
                for (var i = 0; i < 3; i++)
                  tile('Sonde ${i + 1}', t[i]),
              ],
            ),

            const SizedBox(height: 4),

            // Informations batterie
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Text(
                  'Ventilo : ${fan ?? '-'}/6',
                  style: const TextStyle(fontSize: 18),
                ),

                Text(
                  'Tension : ${volt == null ? '-' : volt!.toStringAsFixed(1)} V',
                ),

                Text('Commande : $want'),
              ],
            ),

            const SizedBox(height: 14),

            // Modes
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(
                  value: 'ecu',
                  label: Text('ECU'),
                ),
                ButtonSegment(
                  value: 'auto',
                  label: Text('Auto'),
                ),
                ButtonSegment(
                  value: 'manuel',
                  label: Text('Manuel'),
                ),
              ],

              selected: {mode},

              onSelectionChanged: (s) {
                setState(() {
                  mode = s.first;
                  level = 0;
                });
              },
            ),

            const SizedBox(height: 14),

            // Vitesses manuelles
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (var i = 0; i <= 6; i++)
                  SizedBox(
                    width: 80,
                    height: 56,
                    child: (mode == 'manuel' && manual == i)
                        ? FilledButton(
                            onPressed: () {
                              setState(() => manual = i);
                            },
                            child: Text(i == 0 ? '0 ECU' : '$i'),
                          )
                        : OutlinedButton(
                            onPressed: mode == 'manuel'
                                ? () {
                                    setState(() => manual = i);
                                  }
                                : null,
                            child: Text(i == 0 ? '0 ECU' : '$i'),
                          ),
                  ),
              ],
            ),

            const SizedBox(height: 14),

            // Explication
            Text(
              'Auto : vitesse 3 dès 18 °C, '
              'vitesse 4 dès 23 °C, '
              'vitesse 5 dès 32 °C, '
              'vitesse 6 dès 38 °C. '
              'Descente avec hystérésis de ${hyst.toInt()} °C. '
              'Fermeture automatique si absence ECU pendant 5 secondes.',
              style: const TextStyle(fontSize: 12),
            ),

            const SizedBox(height: 8),

            // Réponse ELM brute
            Text(
              'Réponse brute : $raw',
              style: const TextStyle(fontSize: 10),
            ),
          ],
        ),
      ),
    );
  }
}
