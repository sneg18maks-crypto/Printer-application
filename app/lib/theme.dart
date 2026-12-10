import 'package:flutter/material.dart';

/// Единственный акцентный цвет.
const Color kAccent = Color(0xFF2F6BFF);

/// Палитра: чёрно-белая с тёмной/светлой темой.
class Pal {
  const Pal(this.bg, this.panel, this.line, this.text, this.dim);
  final Color bg, panel, line, text, dim;

  static const _dark = Pal(Color(0xFF0B0B0C), Color(0xFF151517), Color(0xFF26262A), Color(0xFFF4F4F5), Color(0xFF8C8C94));
  static const _light = Pal(Color(0xFFFFFFFF), Color(0xFFF4F4F5), Color(0xFFE4E4E7), Color(0xFF0B0B0C), Color(0xFF71717A));

  static Pal of(BuildContext c) => Theme.of(c).brightness == Brightness.dark ? _dark : _light;
}

class AppTheme {
  static ThemeData light() => _build(Brightness.light);
  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData _build(Brightness b) {
    final p = b == Brightness.dark ? Pal._dark : Pal._light;
    final scheme = ColorScheme(
      brightness: b,
      primary: kAccent,
      onPrimary: Colors.white,
      secondary: kAccent,
      onSecondary: Colors.white,
      error: const Color(0xFFE5484D),
      onError: Colors.white,
      surface: p.bg,
      onSurface: p.text,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: p.bg,
      canvasColor: p.bg,
      splashFactory: NoSplash.splashFactory,
    );
  }
}

ButtonStyle primaryStyle() => FilledButton.styleFrom(
      backgroundColor: kAccent,
      foregroundColor: Colors.white,
      minimumSize: const Size(0, 48),
      elevation: 0,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    );

ButtonStyle softStyle(BuildContext c) {
  final p = Pal.of(c);
  return FilledButton.styleFrom(
    backgroundColor: p.panel,
    foregroundColor: p.text,
    minimumSize: const Size(0, 48),
    elevation: 0,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14), side: BorderSide(color: p.line)),
  );
}

/// Плоская карточка с тонкой рамкой.
class Panel extends StatelessWidget {
  const Panel({super.key, required this.child, this.padding = const EdgeInsets.all(16), this.onTap});
  final Widget child;
  final EdgeInsets padding;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    final box = Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: p.panel,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: p.line),
      ),
      child: child,
    );
    return onTap == null ? box : GestureDetector(onTap: onTap, behavior: HitTestBehavior.opaque, child: box);
  }
}

/// Мелкий заголовок секции.
class Label extends StatelessWidget {
  const Label(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(2, 16, 2, 8),
        child: Text(
          text.toUpperCase(),
          style: TextStyle(fontSize: 11, letterSpacing: 1.2, fontWeight: FontWeight.w600, color: Pal.of(context).dim),
        ),
      );
}

/// Выбор из нескольких значений (минималистичные «таблетки»).
class Pills<T> extends StatelessWidget {
  const Pills({super.key, required this.items, required this.value, required this.onChanged});
  final List<(T, String)> items;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final p = Pal.of(context);
    return Wrap(spacing: 8, runSpacing: 8, children: [
      for (final it in items)
        GestureDetector(
          onTap: () => onChanged(it.$1),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
            decoration: BoxDecoration(
              color: it.$1 == value ? kAccent : Colors.transparent,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: it.$1 == value ? kAccent : p.line),
            ),
            child: Text(
              it.$2,
              style: TextStyle(fontSize: 13, color: it.$1 == value ? Colors.white : p.text, fontWeight: FontWeight.w500),
            ),
          ),
        ),
    ]);
  }
}
