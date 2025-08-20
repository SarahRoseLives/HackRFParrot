import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:hackrf_flutter/hackrf_flutter.dart';
import 'package:path_provider/path_provider.dart';

void main() {
  runApp(const HackRFParrotApp());
}

class HackRFParrotApp extends StatelessWidget {
  const HackRFParrotApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'HackRF Parrot',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        primaryColor: const Color(0xFF1E88E5),
        scaffoldBackgroundColor: const Color(0xFF121212),
        cardColor: const Color(0xFF1E1E1E),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Colors.white),
          bodyMedium: TextStyle(color: Colors.white70),
          titleLarge: TextStyle(color: Colors.white),
        ),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF1E88E5),
          secondary: Color(0xFF00ACC1),
          surface: Color(0xFF1E1E1E),
        ),
      ),
      home: const ParrotControlScreen(),
    );
  }
}

class ParrotControlScreen extends StatefulWidget {
  const ParrotControlScreen({super.key});

  @override
  State<ParrotControlScreen> createState() => _ParrotControlScreenState();
}

class _ParrotControlScreenState extends State<ParrotControlScreen> {
  final HackrfFlutter _hackrf = HackrfFlutter();
  bool _isDeviceConnected = false;
  bool _isRecording = false;
  bool _isTransmitting = false;

  String _statusMessage = "Initializing...";
  String? _selectedFile;
  double _gainValue = 30.0;
  final TextEditingController _frequencyController = TextEditingController(text: "433.92");

  List<String> _recordedFiles = [];
  late final Directory _appDirectory;
  StreamSubscription<Uint8List>? _rxSubscription;
  final BytesBuilder _receivedData = BytesBuilder();

  // Sample rate state
  double _sampleRateMHz = 8.0; // Default 8 MHz

  @override
  void initState() {
    super.initState();
    _initApp();
  }

  @override
  void dispose() {
    _rxSubscription?.cancel();
    super.dispose();
  }

  Future<void> _initApp() async {
    _appDirectory = await getApplicationDocumentsDirectory();
    await _loadRecordedFiles();
    await _initDevice();
  }

  Future<void> _initDevice() async {
    try {
      bool? success = await _hackrf.init();
      if (mounted) {
        if (success ?? false) {
          setState(() {
            _isDeviceConnected = true;
            _statusMessage = "HackRF connected. Ready.";
          });
        } else {
          setState(() {
            _isDeviceConnected = false;
            _statusMessage = "Error: HackRF not found. Please connect it.";
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isDeviceConnected = false;
          _statusMessage = "Error initializing: ${e.toString()}";
        });
      }
    }
  }

  Future<void> _loadRecordedFiles() async {
    final dir = Directory(_appDirectory.path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    final List<FileSystemEntity> entities = await dir.list().toList();
    final files = entities
        .where((e) => e.path.endsWith('.iq'))
        .map((e) => e.uri.pathSegments.last)
        .toList();
    if (mounted) {
      setState(() {
        _recordedFiles = files..sort((a, b) => b.compareTo(a));
      });
    }
  }

  Future<void> _toggleRecording() async {
    if (!_isDeviceConnected) return;

    if (_isRecording) {
      setState(() => _isRecording = false);
      await _rxSubscription?.cancel();
      _rxSubscription = null;
      await _hackrf.stopRx();

      if (_receivedData.length == 0) {
          setState(() => _statusMessage = "Recording stopped. No data captured.");
          return;
      }

      final frequency = _frequencyController.text;
      final timestamp = DateTime.now().toIso8601String().substring(0, 19).replaceAll('T', '_').replaceAll(':', '-');
      final newFile = "${frequency}MHz_${_sampleRateMHz.toStringAsFixed(2)}MHz_gain${_gainValue.round()}_$timestamp.iq";
      final filePath = '${_appDirectory.path}/$newFile';

      setState(() => _statusMessage = "Saving file...");
      await Future.delayed(const Duration(milliseconds: 100));

      final file = File(filePath);
      await file.writeAsBytes(_receivedData.toBytes());
      _receivedData.clear();

      await _loadRecordedFiles();
      setState(() {
        _selectedFile = newFile;
        _statusMessage = "File saved as $newFile";
      });
    } else {
      setState(() {
        _isRecording = true;
        _isTransmitting = false;
        _statusMessage = "Configuring receiver...";
      });

      try {
        final freqHz = (double.parse(_frequencyController.text) * 1e6).toInt();
        final sampleRateHz = (_sampleRateMHz * 1e6).toInt();
        await _hackrf.setFrequency(freqHz);
        await _hackrf.setSampleRate(sampleRateHz);
        await _hackrf.setRxVgaGain(_gainValue.round());
        await _hackrf.setRxLnaGain(32);

        _receivedData.clear();
        _rxSubscription = _hackrf.startRx().listen((data) {
          _receivedData.add(data);
          setState(() => _statusMessage = "RECORDING... (${(_receivedData.length / 1e6).toStringAsFixed(2)} MB)");
        });
      } catch(e) {
        if(mounted) {
          setState(() {
             _isRecording = false;
             _statusMessage = "Error starting RX: ${e.toString()}";
          });
        }
      }
    }
  }

  Future<void> _toggleTransmit() async {
    if (_selectedFile == null || _isRecording || !_isDeviceConnected) return;

    if (_isTransmitting) {
      setState(() => _isTransmitting = false);
    } else {
      setState(() {
        _isTransmitting = true;
        _statusMessage = "Loading IQ data...";
      });

      try {
        final filePath = '${_appDirectory.path}/$_selectedFile';
        final iqData = await File(filePath).readAsBytes();

        if (iqData.isEmpty) {
           setState(() {
             _isTransmitting = false;
             _statusMessage = "Error: IQ file is empty.";
           });
           return;
        }

        final freqHz = (double.parse(_frequencyController.text) * 1e6).toInt();

        // Parse sample rate from filename (e.g. "433.92MHz_8.00MHz_gain30_2025-08-20_22-37-42.iq")
        final RegExp srRegex = RegExp(r'_(\d+(?:\.\d+)?)MHz_gain');
        double fileSampleRateMHz = 8.0; // fallback default
        final match = srRegex.firstMatch(_selectedFile ?? "");
        if (match != null && match.groupCount > 0) {
          fileSampleRateMHz = double.tryParse(match.group(1)!) ?? fileSampleRateMHz;
        }

        final sampleRateHz = (fileSampleRateMHz * 1e6).toInt();
        await _hackrf.setFrequency(freqHz);
        await _hackrf.setSampleRate(sampleRateHz);
        await _hackrf.setTxVgaGain(_gainValue.round());

        await _hackrf.startTx();

        const packetSize = 262144;
        int bytesSent = 0;

        while (_isTransmitting && bytesSent < iqData.length) {
          final remainingBytes = iqData.length - bytesSent;
          final chunkEnd = (bytesSent + min(packetSize, remainingBytes)).toInt();
          Uint8List chunk = iqData.sublist(bytesSent, chunkEnd);

          if (chunk.length < packetSize) {
            final paddedChunk = Uint8List(packetSize)..setRange(0, chunk.length, chunk);
            chunk = paddedChunk;
          }

          await _hackrf.sendData(chunk);
          bytesSent += packetSize;

          setState(() => _statusMessage = "TRANSMITTING... (${(bytesSent / iqData.length * 100).toStringAsFixed(0)}%)");
        }
      } catch (e) {
        _statusMessage = "Transmission error: ${e.toString()}";
      } finally {
        await _hackrf.stopTx();
        if (mounted) {
          setState(() {
            _isTransmitting = false;
            _statusMessage = "Transmission finished.";
          });
        }
      }
    }
  }

  Future<void> _deleteFile(String fileName) async {
    final filePath = '${_appDirectory.path}/$fileName';
    final file = File(filePath);
    if (await file.exists()) {
      await file.delete();
      await _loadRecordedFiles();
      setState(() {
        if (_selectedFile == fileName) {
          _selectedFile = null;
        }
        _statusMessage = "Deleted: $fileName";
      });
    }
  }

  // --- UI Build Methods ---
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            const Icon(Icons.wifi_tethering, size: 28),
            const SizedBox(width: 12),
            const Text('HackRF Parrot'),
          ],
        ),
        backgroundColor: const Color(0xFF1E1E1E),
        elevation: 4.0,
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSectionCard(
              title: 'Parameters',
              children: [
                _buildFrequencyInput(),
                const SizedBox(height: 24),
                _buildGainControl(),
                const SizedBox(height: 24),
                _buildSampleRateControl(),
              ],
            ),
            const SizedBox(height: 20),
            _buildActionButtons(),
            const SizedBox(height: 20),
            _buildStatusDisplay(),
            const SizedBox(height: 20),
            Text(
              "IQ File Library",
              style: Theme.of(context).textTheme.titleLarge?.copyWith(color: Colors.white70),
            ),
            const SizedBox(height: 10),
            Expanded(child: _buildFilesList()),
          ],
        ),
      ),
    );
  }

  Widget _buildSectionCard({required String title, required List<Widget> children}) {
    return Card(
      elevation: 2.0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 16),
            ...children,
          ],
        ),
      ),
    );
  }

  Widget _buildFrequencyInput() {
    return TextField(
      controller: _frequencyController,
      keyboardType: const TextInputType.numberWithOptions(decimal: true),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'^\d+\.?\d*'))],
      style: const TextStyle(
        fontFamily: 'monospace', fontSize: 28, fontWeight: FontWeight.bold, color: Colors.greenAccent),
      decoration: InputDecoration(
        labelText: 'Frequency',
        labelStyle: const TextStyle(color: Colors.white70),
        suffixText: 'MHz',
        suffixStyle: const TextStyle(fontSize: 20, color: Colors.white70),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        filled: true,
        fillColor: Colors.black.withOpacity(0.3),
      ),
    );
  }

  Widget _buildGainControl() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Gain (RX/TX): ${_gainValue.round()} dB', style: const TextStyle(color: Colors.white70, fontSize: 16)),
        Slider(
          value: _gainValue, min: 0, max: 47, divisions: 47,
          label: _gainValue.round().toString(),
          onChanged: (double value) { setState(() => _gainValue = value); },
        ),
      ],
    );
  }

  Widget _buildSampleRateControl() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Sample Rate: ${_sampleRateMHz.toStringAsFixed(2)} MHz', style: const TextStyle(color: Colors.white70, fontSize: 16)),
        Slider(
          value: _sampleRateMHz,
          min: 2, // HackRF can go as low as 2 MHz
          max: 20, // HackRF max is 20 MHz
          divisions: 36,
          label: _sampleRateMHz.toStringAsFixed(2),
          onChanged: _isRecording ? null : (double value) { setState(() => _sampleRateMHz = value); },
        ),
      ],
    );
  }

  Widget _buildActionButtons() {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      children: [
        ElevatedButton.icon(
          onPressed: !_isDeviceConnected || _isTransmitting ? null : _toggleRecording,
          icon: Icon(_isRecording ? Icons.stop_circle_outlined : Icons.fiber_manual_record, color: Colors.white),
          label: Text(_isRecording ? 'Stop' : 'Record'),
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            backgroundColor: _isRecording ? Colors.red.shade700 : Colors.blue.shade700,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
          ),
        ),
        ElevatedButton.icon(
          onPressed: (_selectedFile == null || _isRecording || !_isDeviceConnected) ? null : _toggleTransmit,
          icon: Icon(_isTransmitting ? Icons.stop_circle_outlined : Icons.send),
          label: Text(_isTransmitting ? 'Stop' : 'Transmit'),
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
            textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
            backgroundColor: _isTransmitting ? Colors.orange.shade800 : Theme.of(context).colorScheme.secondary,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(30)),
          ),
        ),
      ],
    );
  }

  Widget _buildStatusDisplay() {
    Color statusColor;
    if (!_isDeviceConnected) {
      statusColor = Colors.grey;
    } else if (_isRecording) {
      statusColor = Colors.redAccent;
    } else if (_isTransmitting) {
      statusColor = Colors.orangeAccent;
    } else {
      statusColor = Colors.greenAccent;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.black.withOpacity(0.4),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.grey.shade700),
      ),
      child: Text(
        _statusMessage,
        textAlign: TextAlign.center,
        style: TextStyle(fontFamily: 'monospace', fontSize: 14, color: statusColor),
      ),
    );
  }

  Widget _buildFilesList() {
    if (_recordedFiles.isEmpty) {
      return const Center(child: Text("No .iq files found. Press Record to capture a signal."));
    }
    return ListView.builder(
      itemCount: _recordedFiles.length,
      itemBuilder: (context, index) {
        final file = _recordedFiles[index];
        final isSelected = file == _selectedFile;
        return Card(
          color: isSelected ? Theme.of(context).colorScheme.primary.withOpacity(0.3) : Theme.of(context).cardColor,
          margin: const EdgeInsets.symmetric(vertical: 4),
          child: ListTile(
            leading: Icon(Icons.waves, color: isSelected ? Theme.of(context).colorScheme.secondary : Colors.grey),
            title: Text(file, style: const TextStyle(fontFamily: 'monospace', fontSize: 14)),
            onTap: () {
              if (_isRecording || _isTransmitting) return;
              setState(() {
                _selectedFile = file;
                _statusMessage = "Selected: $file";
              });
            },
            onLongPress: () async {
              if (_isRecording || _isTransmitting) return;
              final confirm = await showDialog<bool>(
                  context: context,
                  builder: (ctx) => AlertDialog(
                    title: Text("Delete File"),
                    content: Text("Delete $file?"),
                    actions: [
                      TextButton(child: const Text("Cancel"), onPressed: () => Navigator.of(ctx).pop(false)),
                      TextButton(child: const Text("Delete"), onPressed: () => Navigator.of(ctx).pop(true)),
                    ],
                  ),
                );
              if (confirm == true) {
                await _deleteFile(file);
              }
            },
          ),
        );
      },
    );
  }
}