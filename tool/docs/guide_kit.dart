// A small kit for the long Arabic guides (accounting guide, complete
// guide): chapters made of paragraphs, numbered steps, bullet points, tables,
// "example" and "tip" boxes and screenshots, laid out right to left on A4.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:sanitaryware_erp/core/printing/pdf_fonts.dart';
import 'package:sanitaryware_erp/core/printing/pdf_widgets.dart';

/// One piece of a chapter.
sealed class Block {
  const Block();
}

/// A paragraph.
class P extends Block {
  const P(this.text, {this.bold = false});
  final String text;
  final bool bold;
}

/// A small heading inside a chapter.
class H extends Block {
  const H(this.text);
  final String text;
}

/// Bullet points.
class Bullets extends Block {
  const Bullets(this.items);
  final List<String> items;
}

/// Numbered steps.
class Steps extends Block {
  const Steps(this.items);
  final List<String> items;
}

/// A shaded box: an example with numbers, a tip, or a warning.
class Box extends Block {
  const Box(this.title, this.lines, {this.kind = BoxKind.example});
  final String title;
  final List<String> lines;
  final BoxKind kind;
}

enum BoxKind { example, tip, warning }

/// A table: the first row is the header.
class Table extends Block {
  const Table(this.rows, {this.flex});
  final List<List<String>> rows;
  final List<double>? flex;
}

/// A screenshot from docs/screenshots.
class Shot extends Block {
  const Shot(this.name);
  final String name;
}

/// Starts the next block on a new page.
class Break extends Block {
  const Break();
}

class Chapter {
  const Chapter(this.title, this.blocks, {this.newPage = true});
  final String title;
  final List<Block> blocks;
  final bool newPage;
}

String _textOf(Block b) => switch (b) {
      P(:final text) => text,
      H(:final text) => text,
      Bullets(:final items) => items.join(),
      Steps(:final items) => items.join(),
      Box(:final title, :final lines) => title + lines.join(),
      Table(:final rows) => rows.expand((r) => r).join(),
      Shot() || Break() => '',
    };

/// Builds the guide into [outPath]. Fails if Cairo lacks a glyph (a PDF has
/// no font fallback) or a screenshot is missing.
Future<void> buildGuide({
  required String outPath,
  required String title,
  required String subtitle,
  required String footer,
  required List<Chapter> chapters,
  List<String> coverLines = const [],
}) async {
  ByteData font(String name) => ByteData.sublistView(File('assets/fonts/$name').readAsBytesSync());
  final fonts = PdfFonts.fromBytes(regular: font('Cairo-Regular.ttf'), bold: font('Cairo-Bold.ttf'));
  final glyphs = TtfParser(font('Cairo-Regular.ttf')).charToGlyphIndexMap;
  final allText = [
    title,
    subtitle,
    footer,
    ...coverLines,
    for (final c in chapters) ...[c.title, for (final b in c.blocks) _textOf(b)],
  ].join();
  final missing = {for (final r in allText.runes) if (r > 32 && !glyphs.containsKey(r)) String.fromCharCode(r)};
  expect(missing, isEmpty, reason: 'Cairo has no glyph for: ${missing.join(' ')}');

  final bold = pw.TextStyle(fontWeight: pw.FontWeight.bold);
  final doc = pw.Document(theme: fonts.theme, title: title);
  final pageTheme = pw.PageTheme(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.fromLTRB(36, 32, 36, 32),
    textDirection: pw.TextDirection.rtl,
    theme: fonts.theme,
  );

  doc.addPage(pw.Page(
    pageTheme: pageTheme,
    build: (_) => pw.Column(
      mainAxisAlignment: pw.MainAxisAlignment.center,
      children: [
        pw.Text(title, style: pw.TextStyle(fontSize: 30, fontWeight: pw.FontWeight.bold), textAlign: pw.TextAlign.center),
        pw.SizedBox(height: 8),
        pw.Text(subtitle, style: const pw.TextStyle(fontSize: 16), textAlign: pw.TextAlign.center),
        for (final l in coverLines) ...[pw.SizedBox(height: 4), pw.Text(l, textAlign: pw.TextAlign.center)],
        pw.SizedBox(height: 30),
        pw.Container(
          width: 420,
          padding: const pw.EdgeInsets.all(14),
          decoration: pw.BoxDecoration(border: pw.Border.all(color: PdfColors.grey500)),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.Text('المحتويات', style: bold),
              pw.SizedBox(height: 6),
              for (var i = 0; i < chapters.length; i++)
                pw.Text('${i + 1}. ${chapters[i].title}', style: const pw.TextStyle(fontSize: 10.5)),
            ],
          ),
        ),
      ],
    ),
  ));

  pw.Widget bullet(String mark, String text) => pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 3),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [pw.SizedBox(width: 18, child: pw.Text(mark, style: bold)), pw.Expanded(child: pw.Text(text))],
        ),
      );

  List<pw.Widget> render(Block b) => switch (b) {
        P(:final text, bold: final isBold) => [
            pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 6),
              child: pw.Text(text, style: isBold ? bold : null),
            ),
          ],
        H(:final text) => [
            pw.SizedBox(height: 4),
            pw.Text(text, style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold, color: PdfColors.teal800)),
            pw.SizedBox(height: 4),
          ],
        Bullets(:final items) => [for (final t in items) bullet('•', t), pw.SizedBox(height: 4)],
        Steps(:final items) => [for (var i = 0; i < items.length; i++) bullet('${i + 1}.', items[i]), pw.SizedBox(height: 4)],
        Box(:final title, :final lines, :final kind) => [
            pw.Container(
              margin: const pw.EdgeInsets.only(bottom: 8, top: 2),
              padding: const pw.EdgeInsets.all(8),
              decoration: pw.BoxDecoration(
                color: switch (kind) {
                  BoxKind.example => PdfColors.blue50,
                  BoxKind.tip => PdfColors.green50,
                  BoxKind.warning => PdfColors.orange50,
                },
                border: pw.Border.all(
                  color: switch (kind) {
                    BoxKind.example => PdfColors.blue300,
                    BoxKind.tip => PdfColors.green300,
                    BoxKind.warning => PdfColors.orange300,
                  },
                  width: 0.6,
                ),
              ),
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  pw.Text(title, style: bold),
                  pw.SizedBox(height: 3),
                  for (final l in lines) pw.Text(l, style: const pw.TextStyle(fontSize: 10.5)),
                ],
              ),
            ),
          ],
        Table(:final rows, :final flex) => [
            rtlTable(
              columns: [
                for (var i = 0; i < rows.first.length; i++)
                  PdfColumn(rows.first[i], flex: flex == null ? 1 : flex[i]),
              ],
              rows: rows.skip(1).toList(),
              fontSize: 9.5,
            ),
            pw.SizedBox(height: 8),
          ],
        Shot(:final name) => [
            pw.Container(
              constraints: const pw.BoxConstraints(maxHeight: 250),
              decoration: pw.BoxDecoration(border: pw.Border.all(color: PdfColors.grey400, width: 0.5)),
              child: pw.Image(pw.MemoryImage(File('docs/screenshots/$name.png').readAsBytesSync()), fit: pw.BoxFit.contain),
            ),
            pw.SizedBox(height: 8),
          ],
        Break() => [pw.NewPage()],
      };

  doc.addPage(pw.MultiPage(
    pageTheme: pageTheme,
    maxPages: 400,
    footer: (context) => pw.Row(
      mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
      children: [
        pw.Text(footer, style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700)),
        pw.Text('صفحة ${context.pageNumber}', style: const pw.TextStyle(fontSize: 8, color: PdfColors.grey700)),
      ],
    ),
    build: (_) => [
      for (var i = 0; i < chapters.length; i++) ...[
        if (i > 0 && chapters[i].newPage) pw.NewPage(),
        pw.Header(
          level: 1,
          child: pw.Text('${i + 1}. ${chapters[i].title}', style: pw.TextStyle(fontSize: 17, fontWeight: pw.FontWeight.bold)),
        ),
        for (final b in chapters[i].blocks) ...render(b),
      ],
    ],
  ));
  final bytes = await doc.save();
  await File(outPath).writeAsBytes(bytes);
  expect(bytes.length, greaterThan(20000));
}
