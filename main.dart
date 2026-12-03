import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

// ---------- REGLAGES ----------
const cmdPrefix = '3081000';

const normalThresholds = [18.0, 23.0, 32.0, 38.0];
const normalSpeeds = [3, 4, 5, 6];

// Courbe Power : 4 dès 18°C, 5 dès 23°C, 6 dès 30°C
const powerThresholds = [18.0, 23.0, 30.0];
const powerSpeeds = [4, 5, 6];

const hyst = 2.0;

// Nombre de trames ratées consécutives tolérées
// avant de considérer les données perdues (le ventilo garde sa vitesse).
const maxFails = 3;

// Lecture des blocs HV (21D0) tous les N cycles de polling.
// 2 = environ toutes les 1,6 s. Mets 1 pour chaque cycle.
const cellEvery = 2;

// Au-delà de ce délai sans lecture valide, l'affichage repasse à "--"
const cellStale = Duration(seconds: 10);

const defaultHost = '192.168.0.10';
const defaultPort = '35000';

const reconnectDelay = Duration(seconds: 2);
const pollDelay = Duration(milliseconds: 800);
const ecuWatchdogDelay = Duration(milliseconds: 250);
const ecuTimeout = Duration(seconds: 10);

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

  // File d'attente : une seule commande à la fois sur le socket
  Future<void> _last = Future.value();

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

  // send() est sérialisé : plus de collision entre tick(),
  // disconnect() et la commande de relâchement du ventilo.
  Future<String> send(String cmd, {int ms = 1500}) {
    final prev = _last;
    final done = Completer<void>();
    _last = done.future;

    return prev
        .then((_) => _send(cmd, ms))
        .whenComplete(() => done.complete());
  }

  Future<String> _send(String cmd, int ms) async {
    final s = _s;

    if (s == null) {
      throw 'Non connecté';
    }

    _buf.clear();

    final c = Completer<String>();
    _c = c;

    s.write('$cmd\r');

    try {
      final r = await c.future.timeout(Duration(milliseconds: ms));
      return r.replaceAll('>', '').trim();
    } on TimeoutException {
      if (identical(_c, c)) {
        _c = null;
      }

      // Laisse arriver une réponse tardive puis vide le buffer
      // pour qu'elle ne pollue pas la commande suivante.
      await Future.delayed(const Duration(milliseconds: 250));
      _buf.clear();

      return 'TIMEOUT';
    }
  }

  void close() {
    _failPending('Connexion fermée');
    _s?.destroy();
    _s = null;
    _buf.clear();
  }
}

// ---------- DECRYPTAGE DES DONNEES ----------
// parse() accepte le PID attendu (0xCF, 0xD0...)
List<int>? parse(String r, int pid) {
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

  // L'en-tête 61 <PID> doit être au DEBUT de la réponse.
  if (bytes.length >= 2 && bytes[0] == 0x61 && bytes[1] == pid) {
    return bytes.sublist(2);
  }

  return null;
}

// Vérifie qu'une réponse à la commande ventilo n'est pas une erreur
bool cmdOk(String r) {
  final u = r.toUpperCase().replaceAll(RegExp(r'\s+'), '');

  if (u.isEmpty || u == 'TIMEOUT') return false;
  if (u.startsWith('7F')) return false;

  const bad = [
    '?',
    'NODATA',
    'ERROR',
    'UNABLE',
    'STOPPED',
    'BUFFERFULL',
  ];

  for (final b in bad) {
    if (u.contains(b)) return false;
  }

  return true;
}

// ---------- CALCUL TEMPERATURE ----------
double temp(List<int> d, int i) {
  return (d[i] * 256 + d[i + 1]) / 100 - 327.68;
}

// Même formule pour les tensions de blocs
double volt16(List<int> d, int i) {
  return (d[i] * 256 + d[i + 1]) / 100 - 327.68;
}

// ---------- GESTION AUTOMATIQUE ----------
int autoLevel(
  double t,
  int cur,
  List<double> thresholds,
) {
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

  Timer? loop;
  Timer? retryTimer;
  Timer? ecuWatchdog;

  bool ticking = false;
  bool active = false;
  bool connected = false;
  bool connecting = false;
  bool autoReconnect = true;
  bool shutdownTriggered = false;

  bool ecuAlive = false;

  // Sélection automatique effectuée une seule fois
  bool startupCurveSelected = false;

  DateTime? lastValidEcuAt;

  int fails = 0;
  int cmdFails = 0; // échecs consécutifs d'acquittement commande
  int level = 0;
  int manual = 0;
  int want = 0;

  String mode = 'auto';
  String curve = 'normal';

  String status = 'Démarrage...';
  String raw = '';

  double? highestTemp;
  double? intakeTemp;

  int? fan;

  // Tension batterie auxiliaire 12 V
  double? auxVolt;

  // Blocs batterie HV (lecture 21D0)
  int tickCount = 0;
  double? cellMinV;
  double? cellMaxV;
  int? cellMinNo;
  int? cellMaxNo;
  DateTime? cellsAt;

  // Affichage du descriptif de régulation (masqué par défaut)
  bool showHelp = false;

  // ---------- HISTORIQUE ----------
  final List<String> events = [];

  void addEvent(String message) {
    final now = DateTime.now();

    final time =
        '${now.hour.toString().padLeft(2, '0')}:'
        '${now.minute.toString().padLeft(2, '0')}:'
        '${now.second.toString().padLeft(2, '0')}';

    events.insert(0, '$time  $message');

    if (events.length > 40) {
      events.removeLast();
    }
  }

  // ---------- DEMARRAGE ----------
  @override
  void initState() {
    super.initState();

    addEvent('Démarrage application');

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        connect(automatic: true);
      }
    });
  }

  // ---------- RELACHEMENT DU VENTILO ----------
  // Envoie la commande 0 en best-effort (jamais bloquant)
  Future<void> releaseFan() async {
    if (!elm.ok) return;

    try {
      await elm.send('${cmdPrefix}0', ms: 500);
    } catch (_) {}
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

  // ---------- FERMETURE AUTOMATIQUE ----------
  Future<void> closeApplication() async {
    if (shutdownTriggered) return;

    shutdownTriggered = true;

    addEvent('ECU absent depuis 10 secondes');
    addEvent('Fermeture automatique application');

    autoReconnect = false;

    retryTimer?.cancel();
    loop?.cancel();
    ecuWatchdog?.cancel();

    // Tente de rendre la main avant de couper la liaison
    await releaseFan();

    connected = false;
    ecuAlive = false;
    connecting = false;
    active = false;
    ticking = false;
    want = 0;
    level = 0;

    status = 'ECU absent depuis 10 secondes - Fermeture...';

    elm.close();

    await WakelockPlus.disable();

    if (mounted) {
      setState(() {});
    }

    await Future.delayed(
      const Duration(milliseconds: 300),
    );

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
        defaultHost,
        int.parse(defaultPort),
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

        // Toutes les commandes AT (sauf ATZ) doivent répondre OK
        if (c != 'ATZ' && !r.toUpperCase().contains('OK')) {
          throw 'Réponse invalide à $c : $r';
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
      ecuAlive = false;
      fails = 0;
      cmdFails = 0;
      level = 0;
      want = 0;
      active = false;

      // Remise à zéro de la lecture des blocs
      tickCount = 0;
      cellsAt = null;

      status = 'ELM327 connecté - Recherche ECU';

      addEvent('Connexion Wi-Fi ELM327 établie');

      startEcuWatchdog();

      loop?.cancel();

      loop = Timer.periodic(pollDelay, (_) {
        tick();
      });

    } catch (e) {
      elm.close();

      connected = false;
      ecuAlive = false;
      active = false;

      status = 'Connexion impossible : $e';

      addEvent('Échec connexion ELM327');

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
    ecuAlive = false;
    active = false;
    ticking = false;

    addEvent('Coupure connexion Wi-Fi / ELM327');

    // Si le socket répond encore, on rend la main au ventilo
    await releaseFan();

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

    // connected = false AVANT le relâchement : un tick() en cours
    // ne pourra plus renvoyer de commande derrière.
    connected = false;

    if (active) {
      await releaseFan();
    }

    addEvent('Déconnexion volontaire');

    active = false;
    ecuAlive = false;
    ticking = false;
    level = 0;
    want = 0;

    lastValidEcuAt = null;

    elm.close();

    await WakelockPlus.disable();

    status = 'Déconnecté';

    if (mounted) setState(() {});
  }

  // ---------- LECTURE DES BLOCS HV (21D0) ----------
  // N'influence JAMAIS le pilotage du ventilo ni le watchdog ECU :
  // un échec ici est simplement ignoré (l'affichage passe à "--"
  // après cellStale).
  Future<void> readCells() async {
    try {
      final r = await elm.send('21D0', ms: 1200);

      if (shutdownTriggered || !connected) return;

      final d = parse(r, 0xD0);

      if (d == null || d.length < 15) return;

      final vMin = volt16(d, 9); // J,K : tension la plus basse
      final noMin = d[11]; // L : n° du bloc le plus bas
      final vMax = volt16(d, 12); // M,N : tension la plus haute
      final noMax = d[14]; // O : n° du bloc le plus haut

      // Contrôle de vraisemblance (un bloc NiMH est autour de 6-9 V)
      if (!vMin.isFinite ||
          !vMax.isFinite ||
          vMin <= 0 ||
          vMax > 20 ||
          vMax < vMin) {
        return;
      }

      cellMinV = vMin;
      cellMaxV = vMax;
      cellMinNo = noMin;
      cellMaxNo = noMax;
      cellsAt = DateTime.now();
    } catch (_) {
      // ignoré volontairement
    }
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

    // try / catch / finally : ticking est toujours remis à false
    try {
      final r = await elm.send('21CF');

      if (shutdownTriggered || !connected) return;

      raw = r.replaceAll(RegExp(r'\s+'), ' ');

      final d = parse(r, 0xCF);
      var dataValid = false;

      if (d != null && d.length >= 16) {
        // Température entrée d'air batterie
        final air = temp(d, 0);

        // Trois sondes batterie
        final temps = [
          temp(d, 10),
          temp(d, 12),
          temp(d, 14),
        ];

        if (air.isFinite &&
            air >= -40 &&
            air <= 120 &&
            temps.every(
              (v) => v.isFinite && v >= -40 && v <= 120,
            )) {

          intakeTemp = air;

          highestTemp = temps.reduce(
            (a, b) => a > b ? a : b,
          );

          fan = d[8];

          // Octet D (d[3]) = batterie auxiliaire 12 V
          auxVolt = 0.2 * d[3] - 25.6;

          fails = 0;
          dataValid = true;

          status = 'Communication ECU OK';

          // Seule une réponse ECU valide
          // remet le compteur à zéro.
          lastValidEcuAt = DateTime.now();

          if (!ecuAlive) {
            ecuAlive = true;
            addEvent('ECU connecté - Données valides reçues');
          }

          // ---------- COURBE AU DEMARRAGE ----------
          if (!startupCurveSelected) {
            if (air > 25.0) {
              curve = 'power';

              addEvent(
                'Démarrage : air > 25°C - COURBE POWER',
              );
            } else {
              curve = 'normal';

              addEvent(
                'Démarrage : air <= 25°C - COURBE NORMALE',
              );
            }

            startupCurveSelected = true;
            level = 0;
          }
        }
      }

      if (!dataValid) {
        fails++;

        if (fails >= maxFails) {
          status = 'Pas de données ECU valides';

          if (ecuAlive) {
            ecuAlive = false;
            addEvent('Perte de communication ECU');
          }
        } else {
          status = 'Trame ratée ($fails/$maxFails) - vitesse maintenue';
        }
      }

      // Trame ratée mais tolérée : on garde want et level
      final holding = !dataValid && fails < maxFails;

      // Données définitivement perdues : on relâche
      final lost = !dataValid && fails >= maxFails;

      if (holding) {
        // Rien à faire : want et level restent inchangés.
      } else if (lost) {
        want = 0;
        level = 0;
      } else {
        final m = highestTemp!;

        // ---------- MODE MANUEL ----------
        if (mode == 'manuel') {
          want = (m >= 45.0 && manual < 6)
              ? 6
              : manual;
        }

        // ---------- COURBES AUTOMATIQUES ----------
        else {
          final thresholds = curve == 'normal'
              ? normalThresholds
              : powerThresholds;

          final speeds = curve == 'normal'
              ? normalSpeeds
              : powerSpeeds;

          level = autoLevel(
            m,
            level,
            thresholds,
          );

          want = level == 0
              ? 0
              : speeds[level - 1];
        }
      }

      // ---------- ENVOI COMMANDE ----------
      if (shutdownTriggered || !connected) return;

      final cr = await elm.send('$cmdPrefix$want', ms: 600);

      if (shutdownTriggered || !connected) return;

      // Le pilotage n'est "actif" que si la commande est acquittée
      if (cmdOk(cr)) {
        cmdFails = 0;
        active = true;
      } else {
        cmdFails++;

        if (cmdFails >= maxFails && active) {
          active = false;
          addEvent('Commande ventilo non acquittée : $cr');
        }
      }

      // Lecture des blocs HV APRES la commande ventilo,
      // pour ne jamais retarder le pilotage. Uniquement si l'ECU répond.
      tickCount++;

      if (dataValid && tickCount % cellEvery == 0) {
        await readCells();
      }

    } catch (e) {
      status = 'Erreur : $e';

      if (!elm.ok) {
        await handleConnectionLost();
      }
    } finally {
      ticking = false;

      if (mounted && !shutdownTriggered) {
        setState(() {});
      }
    }
  }

  // ---------- COULEUR TEMPERATURE ----------
  Color tc(double v) {
    return v < 18
        ? Colors.greenAccent
        : (v < 38
            ? Colors.amber
            : Colors.redAccent);
  }

  // Couleur du halo des LED
  static const Color glowColor = Color.fromRGBO(105, 240, 174, 0.7);

  // ---------- LED CONNEXION ECU ----------
  Widget ecuLed() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Container(
          width: 15,
          height: 15,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: ecuAlive
                ? Colors.greenAccent
                : Colors.grey,
            boxShadow: ecuAlive
                ? [
                    const BoxShadow(
                      color: glowColor,
                      blurRadius: 10,
                      spreadRadius: 2,
                    ),
                  ]
                : [],
          ),
        ),
        const SizedBox(width: 8),
        Text(
          ecuAlive
              ? 'ECU CONNECTÉ'
              : 'ECU NON CONNECTÉ',
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.bold,
            color: ecuAlive
                ? Colors.greenAccent
                : Colors.grey,
          ),
        ),
      ],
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
                    const BoxShadow(
                      color: glowColor,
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

  // ---------- BOUTONS COURBES ----------
  // Texte forcé sur une seule ligne : FittedBox réduit la
  // taille du texte si besoin pour qu'il rentre dans le bouton.
  Widget curveButtons() {
    return Row(
      children: [
        Expanded(
          child: FilledButton(
            onPressed: () {
              setState(() {
                curve = 'normal';
                mode = 'auto';
                level = 0;

                addEvent('Sélection courbe NORMALE');
              });
            },
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              backgroundColor:
                  curve == 'normal' && mode == 'auto'
                      ? Colors.green.shade800
                      : Colors.grey.shade800,
            ),
            child: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                'COURBE NORMALE',
                maxLines: 1,
                softWrap: false,
              ),
            ),
          ),
        ),

        const SizedBox(width: 8),

        Expanded(
          child: FilledButton(
            onPressed: () {
              setState(() {
                curve = 'power';
                mode = 'auto';
                level = 0;

                addEvent('Sélection courbe POWER');
              });
            },
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              backgroundColor:
                  curve == 'power' && mode == 'auto'
                      ? Colors.deepOrange.shade800
                      : Colors.grey.shade800,
            ),
            child: const FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                'COURBE POWER',
                maxLines: 1,
                softWrap: false,
              ),
            ),
          ),
        ),
      ],
    );
  }

  // ---------- MODE MANUEL ----------
  Widget manualButton() {
    return OutlinedButton(
      onPressed: () {
        setState(() {
          if (mode == 'manuel') {
            mode = 'auto';
            level = 0;

            addEvent('Retour régulation automatique');
          } else {
            mode = 'manuel';
            level = 0;

            addEvent('Passage en mode manuel');
          }
        });
      },
      child: Text(
        mode == 'manuel'
            ? 'REPRENDRE LA COURBE AUTOMATIQUE'
            : 'PASSER EN MODE MANUEL',
      ),
    );
  }

  // ---------- BLOCS BATTERIE HV ----------
  Widget cellRow(String label, String value, {Color? color}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              label,
              style: const TextStyle(fontSize: 14),
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 16,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget cellsCard() {
    final at = cellsAt;

    final fresh = at != null &&
        DateTime.now().difference(at) < cellStale &&
        cellMinV != null &&
        cellMaxV != null &&
        cellMinNo != null &&
        cellMaxNo != null;

    final delta = fresh ? cellMaxV! - cellMinV! : null;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Center(
              child: Text(
                'BLOCS BATTERIE HV',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),

            const Divider(),

            cellRow(
              'Écart max entre blocs',
              delta == null
                  ? '-- V'
                  : '${delta.toStringAsFixed(2)} V',
            ),

            cellRow(
              'Tension la plus haute',
              fresh
                  ? 'Bloc $cellMaxNo : ${cellMaxV!.toStringAsFixed(2)} V'
                  : '-- V',
              color: Colors.orangeAccent,
            ),

            cellRow(
              'Tension la plus basse',
              fresh
                  ? 'Bloc $cellMinNo : ${cellMinV!.toStringAsFixed(2)} V'
                  : '-- V',
              color: Colors.lightBlueAccent,
            ),
          ],
        ),
      ),
    );
  }

  // ---------- DESCRIPTIF REDUCTIBLE ----------
  Widget helpToggle() {
    return OutlinedButton.icon(
      onPressed: () {
        setState(() {
          showHelp = !showHelp;
        });
      },
      icon: Icon(
        showHelp ? Icons.expand_less : Icons.expand_more,
      ),
      label: Text(
        showHelp
            ? 'MASQUER LE DESCRIPTIF'
            : 'AFFICHER LE DESCRIPTIF',
      ),
    );
  }

  Widget helpContent() {
    return const Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(height: 8),

        Text(
          'COURBE NORMALE\n'
          'Vitesse 3 dès 18°C\n'
          'Vitesse 4 dès 23°C\n'
          'Vitesse 5 dès 32°C\n'
          'Vitesse 6 dès 38°C',
          style: TextStyle(fontSize: 12),
        ),

        SizedBox(height: 8),

        Text(
          'COURBE POWER\n'
          'Vitesse 4 dès 18°C\n'
          'Vitesse 5 dès 23°C\n'
          'Vitesse 6 dès 30°C',
          style: TextStyle(fontSize: 12),
        ),

        SizedBox(height: 8),

        Text(
          'Hystérésis : 2°C\n'
          'Polling : 800 ms\n'
          'Blocs HV (21D0) : lecture toutes les 2 boucles, '
          'sans effet sur le pilotage.\n'
          'Tolérance : 3 trames ratées consécutives '
          '(vitesse maintenue), puis ventilo relâché (0).\n'
          'Fermeture automatique après 10 secondes '
          'sans réponse ECU valide.\n'
          'Sélection initiale : air entrant > 25°C = Power, '
          'sinon Normal.',
          style: TextStyle(fontSize: 12),
        ),
      ],
    );
  }

  // ---------- HISTORIQUE ----------
  Widget eventHistory() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'FIL DE L’EAU - COMMUNICATION ECU',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 14,
              ),
            ),

            const Divider(),

            if (events.isEmpty)
              const Text(
                'Aucun événement enregistré',
                style: TextStyle(color: Colors.grey),
              ),

            for (final event in events)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(
                      Icons.history,
                      size: 15,
                      color: Colors.blueGrey,
                    ),

                    const SizedBox(width: 7),

                    Expanded(
                      child: Text(
                        event,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ),

            const SizedBox(height: 8),

            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () {
                  setState(() {
                    events.clear();
                  });
                },
                child: const Text('Effacer l’historique'),
              ),
            ),
          ],
        ),
      ),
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

            // CONNEXION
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

            // STATUT
            Padding(
              padding: const EdgeInsets.all(8),
              child: Text(
                status,
                textAlign: TextAlign.center,
              ),
            ),

            // LED ECU
            ecuLed(),

            const SizedBox(height: 10),

            // LED PILOTAGE
            poolingLed(),

            const SizedBox(height: 16),

            // TEMPERATURE MAXIMALE
            Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Column(
                  children: [
                    const Text(
                      'TEMPÉRATURE MAXIMALE BATTERIE',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                      ),
                    ),

                    const SizedBox(height: 8),

                    Text(
                      highestTemp == null
                          ? '-- °C'
                          : '${highestTemp!.toStringAsFixed(1)} °C',
                      style: TextStyle(
                        fontSize: 48,
                        fontWeight: FontWeight.bold,
                        color: highestTemp == null
                            ? null
                            : tc(highestTemp!),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // TEMPERATURE AIR ENTRANT
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Expanded(
                      child: Text(
                        'Air entrant batterie',
                        style: TextStyle(fontSize: 15),
                      ),
                    ),

                    Text(
                      intakeTemp == null
                          ? '-- °C'
                          : '${intakeTemp!.toStringAsFixed(1)} °C',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        color: intakeTemp == null
                            ? null
                            : tc(intakeTemp!),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 8),

            // INFORMATIONS
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Text(
                  'Ventilo : ${fan ?? '-'}/6',
                  style: const TextStyle(fontSize: 16),
                ),

                // Tension batterie auxiliaire 12 V
                Text(
                  'Batt. 12V : '
                  '${auxVolt == null ? '-' : auxVolt!.toStringAsFixed(1)} V',
                ),

                Text('Commande : $want'),
              ],
            ),

            const SizedBox(height: 18),

            // COURBES AUTOMATIQUES
            const Text(
              'RÉGULATION AUTOMATIQUE',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontWeight: FontWeight.bold,
              ),
            ),

            const SizedBox(height: 8),

            curveButtons(),

            const SizedBox(height: 8),

            // MODE MANUEL
            manualButton(),

            const SizedBox(height: 12),

            // VITESSES MANUELLES
            if (mode == 'manuel') ...[
              const Text(
                'VITESSE VENTILATEUR MANUELLE',
                textAlign: TextAlign.center,
                style: TextStyle(fontWeight: FontWeight.bold),
              ),

              const SizedBox(height: 8),

              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i <= 6; i++)
                    SizedBox(
                      width: 80,
                      height: 56,
                      child: manual == i
                          ? FilledButton(
                              onPressed: () {
                                setState(() {
                                  manual = i;
                                });
                              },
                              child: Text('$i'),
                            )
                          : OutlinedButton(
                              onPressed: () {
                                setState(() {
                                  manual = i;
                                });
                              },
                              child: Text('$i'),
                            ),
                    ),
                ],
              ),

              const SizedBox(height: 12),
            ],

            // BLOCS BATTERIE HV (à la place du descriptif)
            const Divider(),

            cellsCard(),

            // DESCRIPTIF REDUCTIBLE
            helpToggle(),

            if (showHelp) helpContent(),

            const SizedBox(height: 12),

            // REPONSE BRUTE
            const Divider(),

            const Text(
              'RÉPONSE ELM BRUTE',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                fontSize: 12,
              ),
            ),

            Text(
              raw.isEmpty ? '--' : raw,
              style: const TextStyle(fontSize: 10),
            ),

            const SizedBox(height: 12),

            // FIL DE L'EAU - TOUT EN BAS
            eventHistory(),
          ],
        ),
      ),
    );
  }
}
