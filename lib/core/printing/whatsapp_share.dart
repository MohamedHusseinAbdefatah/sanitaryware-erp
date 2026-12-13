import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../dates.dart';
import '../money.dart';
import '../providers.dart';
import '../widgets/feedback.dart';
import 'documents.dart';
import 'pdf_fonts.dart';
import 'print_actions.dart';

/// An Egyptian mobile as WhatsApp wants it (20 and the number without its
/// leading 0), or null when [phone] does not look like a number.
String? whatsappNumber(String? phone) {
  var digits = (phone ?? '').replaceAll(RegExp(r'[^0-9+]'), '');
  if (digits.startsWith('+')) digits = digits.substring(1);
  if (digits.startsWith('00')) digits = digits.substring(2);
  if (digits.length < 8) return null;
  if (digits.startsWith('0')) return '20${digits.substring(1)}';
  if (digits.startsWith('1') && digits.length == 10) return '20$digits';
  return digits;
}

/// A name Windows accepts for a file.
String safeFileName(String name) => name.replaceAll(RegExp(r'[\/:*?"<>|]'), '-').trim();

/// Asks for the WhatsApp number when the customer or supplier has none (or
/// it is not a mobile), so the chat opens on it. Null = cancelled.
Future<String?> _askNumber(BuildContext context, String? phone) async {
  final c = TextEditingController(text: phone ?? '');
  final typed = await showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('رقم واتساب'),
      content: SizedBox(
        width: 380,
        child: TextField(
          controller: c,
          autofocus: true,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(labelText: 'رقم الموبايل', hintText: '01xxxxxxxxx'),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, c.text), child: const Text('فتح المحادثة')),
      ],
    ),
  );
  c.dispose();
  return typed;
}

/// Builds the document as a PDF, saves it in the data folder's
/// "مستندات مرسلة", puts the file on the clipboard and opens WhatsApp on
/// the customer's or supplier's chat with [message] typed. In WhatsApp
/// Desktop the PDF is then pasted into the chat by itself: press Enter to
/// send. If that does not happen, Ctrl+V pastes it.
Future<void> shareOnWhatsApp(
  BuildContext context,
  WidgetRef ref, {
  required String name,
  required String? phone,
  required Future<Uint8List> Function(PrintCompany company, PdfFonts fonts) build,
  String? message,
}) async {
  var number = whatsappNumber(phone);
  if (number == null) {
    final typed = await _askNumber(context, phone);
    if (typed == null || !context.mounted) return;
    number = whatsappNumber(typed);
  }
  final file = await runGuarded(context, () async {
    final company = await loadPrintCompany(ref);
    final fonts = await PdfFonts.load();
    final bytes = await build(company, fonts);
    final dir = Directory(p.join(ref.read(databaseFileProvider).parent.path, 'مستندات مرسلة'));
    await dir.create(recursive: true);
    final f = File(p.join(dir.path, '${safeFileName(name)}.pdf'));
    await f.writeAsBytes(bytes, flush: true);
    return f;
  });
  if (file == null || !context.mounted) return;
  final copied = await _copyFileToClipboard(file.path);
  final app = await _openWhatsApp(number, text: message);
  final pasted = copied && app && number != null && await _pasteIntoWhatsApp();
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('إرسال على واتساب'),
      content: SizedBox(
        width: 460,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(number == null
              ? 'لا يوجد رقم هاتف صالح؛ اختر المحادثة في واتساب.'
              : 'فُتحت محادثة الرقم $number في واتساب.'),
          const SizedBox(height: 8),
          Text(pasted
              ? 'ملف PDF اتلصق في المحادثة: اضغط Enter (إرسال) في واتساب.'
              : copied
                  ? 'ملف PDF منسوخ: في المحادثة اضغط Ctrl+V ثم إرسال.'
                  : 'اسحب الملف من المجلد إلى المحادثة ثم إرسال.'),
          const SizedBox(height: 8),
          SelectableText(file.path, style: const TextStyle(fontSize: 12)),
        ]),
      ),
      actions: [
        TextButton(
          onPressed: () => Process.run('explorer', ['/select,', file.path]),
          child: const Text('فتح المجلد'),
        ),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('تم')),
      ],
    ),
  );
}

Future<bool> _copyFileToClipboard(String path) async {
  if (!Platform.isWindows) return false;
  try {
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      'Set-Clipboard -LiteralPath \$env:ERP_SHARE_FILE',
    ], environment: {'ERP_SHARE_FILE': path});
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Opens the chat with [phone] in WhatsApp with [text] typed, ready to send.
Future<void> openWhatsAppText(String? phone, String text) => _openWhatsApp(whatsappNumber(phone), text: text);

/// Brings WhatsApp Desktop forward once the chat has opened and pastes the
/// copied PDF into it (Ctrl+V). True when WhatsApp's window was found.
Future<bool> _pasteIntoWhatsApp() async {
  try {
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'$w = New-Object -ComObject WScript.Shell; '
          r'for ($i = 0; $i -lt 12; $i++) { Start-Sleep -Milliseconds 500; '
          r'if ($w.AppActivate("WhatsApp")) { Start-Sleep -Milliseconds 1500; '
          r'if ($w.AppActivate("WhatsApp")) { $w.SendKeys("^v"); exit 0 } } }; exit 1',
    ]);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// Is WhatsApp Desktop installed (its whatsapp:// links work)?
Future<bool> _hasWhatsAppApp() async {
  try {
    if ((await Process.run('reg', ['query', r'HKCR\whatsapp'])).exitCode == 0) return true;
    if ((await Process.run('reg', ['query', r'HKCU\Software\Classes\whatsapp'])).exitCode == 0) return true;
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      'if (Get-AppxPackage -Name *WhatsApp*) { exit 0 } else { exit 1 }',
    ]);
    return r.exitCode == 0;
  } catch (_) {
    return false;
  }
}

/// WhatsApp Desktop when it is installed, otherwise WhatsApp Web. True when
/// the desktop app was used.
Future<bool> _openWhatsApp(String? number, {String? text}) async {
  if (!Platform.isWindows) return false;
  final app = await _hasWhatsAppApp();
  final t = text == null ? '' : Uri.encodeComponent(text);
  final url = app
      ? (number == null
          ? (text == null ? 'whatsapp://' : 'whatsapp://send?text=$t')
          : 'whatsapp://send?phone=$number${text == null ? '' : '&text=$t'}')
      : (number == null ? 'https://web.whatsapp.com/' : 'https://wa.me/$number${text == null ? '' : '?text=$t'}');

  // Start-Process hands the link to Windows as is (the & in it included).
  var opened = false;
  try {
    final r = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      r'Start-Process $env:ERP_WA_URL',
    ], environment: {'ERP_WA_URL': url});
    opened = r.exitCode == 0;
  } catch (_) {}
  if (!opened) {
    try {
      await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
    } catch (_) {}
  }
  return app;
}

Future<void> shareSalesInvoice(BuildContext context, WidgetRef ref, int invoiceId) async {
  final d = await ref.read(salesServiceProvider).detail(invoiceId);
  if (!context.mounted) return;
  await shareOnWhatsApp(context, ref,
      name: 'فاتورة بيع ${d.invoice.number}',
      phone: d.customer?.phone,
      message: [
        'فاتورة رقم ${d.invoice.number} بتاريخ ${formatDate(d.invoice.date)}',
        'الإجمالي: ${formatMoney(d.invoice.total)} جنيه',
        if (d.paid > 0) 'المدفوع: ${formatMoney(d.paid)} جنيه',
        if (d.remaining > 0) 'المتبقي: ${formatMoney(d.remaining)} جنيه',
      ].join('\n'),
      build: (company, fonts) => salesInvoicePdf(d, company, fonts));
}

Future<void> sharePurchaseInvoice(BuildContext context, WidgetRef ref, int invoiceId) async {
  final d = await ref.read(purchaseServiceProvider).detail(invoiceId);
  if (!context.mounted) return;
  await shareOnWhatsApp(context, ref,
      name: 'فاتورة شراء ${d.invoice.number}',
      phone: d.supplier.phone,
      message: 'فاتورة شراء رقم ${d.invoice.number} بتاريخ ${formatDate(d.invoice.date)} — '
          'الإجمالي ${formatMoney(d.invoice.total)} جنيه',
      build: (company, fonts) => purchaseInvoicePdf(d, company, fonts));
}

/// The «إذن استلام» of a sale on WhatsApp, to the customer.
Future<void> sharePickupNote(BuildContext context, WidgetRef ref, int invoiceId) async {
  final d = await ref.read(salesServiceProvider).detail(invoiceId);
  final lines = await pickupLinesFor(ref.read(databaseProvider), d);
  if (!context.mounted) return;
  await shareOnWhatsApp(context, ref,
      name: 'إذن استلام ${d.invoice.number}',
      phone: d.customer?.phone,
      build: (company, fonts) => pickupNotePdf(d, lines, company, fonts));
}
