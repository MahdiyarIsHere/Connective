import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'server_order.dart';

/// Shared by server import and Connective Link. Each caller validates its own payload.
class QrScannerPage extends StatefulWidget {
  const QrScannerPage({super.key});

  @override
  State<QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<QrScannerPage> {
  bool _handled = false;
  bool _picking = false;
  final scanner = MobileScannerController();
  @override
  void dispose() {
    scanner.dispose();
    super.dispose();
  }

  void detect(BarcodeCapture capture) {
    if (!mounted || _handled || ModalRoute.isCurrentOf(context) != true) return;
    final code = capture.barcodes
        .map((b) => b.rawValue)
        .whereType<String>()
        .where((v) => v.isNotEmpty)
        .firstOrNull;
    if (code == null) return;
    _handled = true;
    Navigator.pop(context, code);
  }

  Future<void> gallery() async {
    if (_picking || _handled) return;
    _picking = true;
    try {
      final path = (await FilePicker.platform.pickFiles(type: FileType.image))
          ?.files
          .single
          .path;
      if (path == null || !mounted || _handled) return;
      final result = await scanner.analyzeImage(path);
      if (result != null) detect(result);
    } catch (_) {
      // Show the same retry prompt for unreadable images and missing codes.
    } finally {
      _picking = false;
    }
    if (mounted && !_handled && ModalRoute.isCurrentOf(context) == true) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(tr(context, 'Could not read a QR code from this image.',
              'خواندن کد QR از تصویر ممکن نشد.'))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          title: Text(tr(context, 'Scan QR code', 'اسکن کد QR')),
          actions: [
            IconButton(
                tooltip: tr(context, 'Choose image', 'انتخاب تصویر'),
                onPressed: gallery,
                icon: const Icon(Icons.photo_library_outlined))
          ],
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
        ),
        body: MobileScanner(controller: scanner, onDetect: detect),
      );
}
