import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

// ---------- Réglages (à ajuster) ----------
const cmdPrefix = '3081000'; // + vitesse 0..6, en-tête 7E3 (0 = ECU normal)
const thresholds = [35.0, 45.0]; // °C
const autoSpeeds = [5, 6]; // vitesse 5 dès 35 °C, vitesse 6 dès 45 °C
const hyst = 2.0; // hystérésis en °C (retour à l'ECU sous 33 °C)

void main() => runApp(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData.dark(useMaterial3: true),
    home: const Home()));

// ---------- Client ELM327 WiFi (socket TCP) ----------
class Elm {
  Socket? _s;
  final _buf = StringBuffer();
  Completer<String>? _c;
  bool get ok => _s != null;

  Future<void> connect(String host, int port) async {
    final s = await Socket.connect(host, port,
        timeout: const Duration(seconds: 5));
    _s = s;
    s.listen((d) {
      _buf.write(String.fromCharCodes(d));
      if (_buf.toString().contains('>')) {
        final r = _buf.toString();
        _buf.clear();
        _c?.complete(r);
        _c = null;
      }
    }, onError: (_) {
      _c?.completeError('socket');
      _c = null;
    }, onDone: () {
      _c?.completeError('connexion fermée');
      _c = null;
      _s = null;
    });
  }

  Future<String> send(String cmd, {int ms = 1500}) async {
    final s = _s;
    if (s == null) throw 'non connecté';
    _buf.clear();
    final c = _c = Completer<String>();
    s.write('$cmd\r');
    final r = await c.future.timeout(Duration(milliseconds: ms),
        onTimeout: () {
      _c = null;
      return 'TIMEOUT';
    });
    return r.replaceAll('>', '').trim();
  }

  void close() {
    _s?.destroy();
    _s = null;
  }
}

// Réponse 21CF -> octets de données (après "61 CF"), ou null
List<int>? parse(String r) {
  final bytes = <int>[];
  for (var line in r.split(RegExp(r'[\r\n]+'))) {
    line = line.trim().toUpperCase();
    if (line.isEmpty) continue;
    final m = RegExp(r'^[0-9A-F]:(.*)$').firstMatch(line);
    if (m != null) {
      line = m.group(1)!;
    } else if (RegExp(r'^[0-9A-F]{3}$').hasMatch(line)) {
      continue; // ligne de longueur ISO-TP
    }
    final h = line.replaceAll(' ', '');
    if (!RegExp(r'^([0-9A-F]{2})+$').hasMatch(h)) continue;
    for (var i = 0; i < h.length; i += 2) {
      bytes.add(int.parse(h.substring(i, i + 2), radix: 16));
    }
  }
  for (var i = 0; i < bytes.length - 1; i++) {
    if (bytes[i] == 0x61 && bytes[i + 1] == 0xCF) return bytes.sublist(i + 2);
  }
  return null;
}

// Température : (256*hi + lo)/100 - 327.68 °C
double temp(List<int> d, int i) => (d[i] * 256 + d[i + 1]) / 100 - 327.68;

// Palier auto avec hystérésis (0 = ECU, 1..4 = autoSpeeds)
int autoLevel(double t, int cur) {
  var up = 0, down = 0;
  for (var i = 0; i < thresholds.length; i++) {
    if (t >= thresholds[i]) up = i + 1;
    if (t >= thresholds[i] - hyst) down = i + 1;
  }
  final held = cur < down ? cur : down;
  return up > held ? up : held;
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final elm = Elm();
  final host = TextEditingController(text: '192.168.0.10');
  final port = TextEditingController(text: '35000');
  Timer? loop;
  bool ticking = false, active = false, connected = false;
  int fails = 0, level = 0, manual = 0, want = 0;
  String mode = 'ecu', status = 'Déconnecté', raw = '';
  List<double?> t = [null, null, null];
  int? fan;
  double? volt;

  Future<void> connect() async {
    setState(() => status = 'Connexion…');
    try {
      await elm.connect(host.text.trim(), int.parse(port.text.trim()));
      for (final c in [
        'ATZ', 'ATE0', 'ATL0', 'ATS0', 'ATH0', 'ATSP6', 'ATSH7E3', 'ATST40'
      ]) {
        await elm.send(c, ms: c == 'ATZ' ? 3000 : 1500);
      }
      WakelockPlus.enable();
      connected = true;
      fails = 0;
      status = 'Connecté';
      loop = Timer.periodic(const Duration(milliseconds: 800), (_) => tick());
    } catch (e) {
      status = 'Erreur : $e';
      elm.close();
    }
    if (mounted) setState(() {});
  }

  Future<void> disconnect() async {
    loop?.cancel();
    if (elm.ok && active) {
      try {
        await elm.send('${cmdPrefix}0', ms: 600); // rend la main à l'ECU
      } catch (_) {}
    }
    active = false;
    elm.close();
    WakelockPlus.disable();
    connected = false;
    ticking = false;
    status = 'Déconnecté';
    if (mounted) setState(() {});
  }

  Future<void> tick() async {
    if (ticking || !elm.ok) return;
    ticking = true;
    try {
      final r = await elm.send('21CF');
      raw = r.replaceAll(RegExp(r'\s+'), ' ');
      final d = parse(r);
      if (d != null && d.length >= 16) {
        fails = 0;
        t = [temp(d, 10), temp(d, 12), temp(d, 14)];
        fan = d[8];
        volt = 0.2 * d[2] - 25.6;
        status = 'OK';
      } else if (++fails >= 3) {
        status = 'Pas de données (contact mis ?)';
      }
      final m =
          t.whereType<double>().fold<double>(-999, (a, b) => b > a ? b : a);
      final valid = fails < 3 && m > -999;
      if (mode == 'manuel') {
        // sécurité : au-delà du dernier seuil, on force la vitesse max
        want = (valid && m >= thresholds.last && manual < 6) ? 6 : manual;
      } else if (mode == 'auto') {
        if (!valid) {
          want = 0;
        } else {
          level = autoLevel(m, level);
          want = level == 0 ? 0 : autoSpeeds[level - 1];
        }
      } else {
        want = 0;
      }
      if (mode != 'ecu' || active) {
        await elm.send('$cmdPrefix$want', ms: 600);
        active = mode != 'ecu';
      }
    } catch (e) {
      status = 'Erreur : $e';
      if (!elm.ok) await disconnect();
    }
    ticking = false;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    loop?.cancel();
    elm.close();
    super.dispose();
  }

  Color tc(double v) => v < thresholds[0]
      ? Colors.greenAccent
      : (v < thresholds[1] ? Colors.amber : Colors.redAccent);

  Widget tile(String label, double? v) => Expanded(
        child: Card(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Column(children: [
              Text(label),
              Text(v == null ? '--' : '${v.toStringAsFixed(1)}°',
                  style: TextStyle(
                      fontSize: 30,
                      fontWeight: FontWeight.w700,
                      color: v == null ? null : tc(v))),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Ventilo batterie HV')),
      body: SafeArea(
        child: ListView(padding: const EdgeInsets.all(12), children: [
          Row(children: [
            Expanded(
                flex: 3,
                child: TextField(
                    controller: host,
                    enabled: !connected,
                    decoration: const InputDecoration(labelText: 'IP'))),
            const SizedBox(width: 8),
            Expanded(
                child: TextField(
                    controller: port,
                    enabled: !connected,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: 'Port'))),
          ]),
          const SizedBox(height: 8),
          FilledButton(
              onPressed: connected ? disconnect : connect,
              child: Text(connected ? 'Déconnecter' : 'Connecter')),
          Padding(
              padding: const EdgeInsets.all(6),
              child: Text(status, textAlign: TextAlign.center)),
          Row(children: [for (var i = 0; i < 3; i++) tile('Sonde ${i + 1}', t[i])]),
          Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
            Text('Ventilo : ${fan ?? '-'}/6',
                style: const TextStyle(fontSize: 18)),
            Text('Tension : ${volt == null ? '-' : volt!.toStringAsFixed(1)} V'),
            Text('Commande : $want'),
          ]),
          const SizedBox(height: 14),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'ecu', label: Text('ECU')),
              ButtonSegment(value: 'auto', label: Text('Auto')),
              ButtonSegment(value: 'manuel', label: Text('Manuel')),
            ],
            selected: {mode},
            onSelectionChanged: (s) => setState(() => mode = s.first),
          ),
          const SizedBox(height: 14),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (var i = 0; i <= 6; i++)
              SizedBox(
                width: 80,
                height: 56,
                child: (mode == 'manuel' && manual == i)
                    ? FilledButton(
                        onPressed: () => setState(() => manual = i),
                        child: Text(i == 0 ? '0 ECU' : '$i'))
                    : OutlinedButton(
                        onPressed: mode == 'manuel'
                            ? () => setState(() => manual = i)
                            : null,
                        child: Text(i == 0 ? '0 ECU' : '$i')),
              ),
          ]),
          const SizedBox(height: 14),
          Text(
              'Auto : vitesse ${autoSpeeds[0]} dès ${thresholds[0].toInt()} °C, '
              'vitesse ${autoSpeeds[1]} dès ${thresholds[1].toInt()} °C, '
              'retour à l\'ECU sous ${(thresholds[0] - hyst).toInt()} °C. '
              'Garde l\'appli ouverte à l\'écran : sinon la commande s\'arrête.',
              style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          Text('Réponse brute : $raw', style: const TextStyle(fontSize: 10)),
        ]),
      ),
    );
  }
}
