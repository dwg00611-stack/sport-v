import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

Route<void> playerRoute(Widget child) => PageRouteBuilder<void>(
  settings: const RouteSettings(name: 'player'),
  opaque: true,
  transitionDuration: const Duration(milliseconds: 260),
  reverseTransitionDuration: const Duration(milliseconds: 220),
  pageBuilder: (context, animation, secondaryAnimation) =>
      _DesktopPlayerBackWrapper(child: child),
  transitionsBuilder: (context, animation, secondaryAnimation, child) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return SlideTransition(
      position: Tween<Offset>(
        begin: const Offset(0, 1),
        end: Offset.zero,
      ).animate(curved),
      child: child,
    );
  },
);

class _DesktopPlayerBackWrapper extends StatefulWidget {
  const _DesktopPlayerBackWrapper({required this.child});
  final Widget child;

  @override
  State<_DesktopPlayerBackWrapper> createState() =>
      _DesktopPlayerBackWrapperState();
}

class _DesktopPlayerBackWrapperState extends State<_DesktopPlayerBackWrapper> {
  bool _hovered = false;

  void _goBack() {
    if (Navigator.of(context).canPop()) {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux) {
      return widget.child;
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): _goBack,
        const SingleActivator(LogicalKeyboardKey.backspace): _goBack,
      },
      child: Listener(
        onPointerDown: (event) {
          // 鼠标右键 (2) 或鼠标侧键后退 (8) 直接触发返回
          if (event.buttons == 2 || event.buttons == 8) {
            _goBack();
          }
        },
        child: Stack(
          children: [
            widget.child,
            Positioned(
              top: 14,
              left: 14,
              child: SafeArea(
                child: MouseRegion(
                  onEnter: (_) => setState(() => _hovered = true),
                  onExit: (_) => setState(() => _hovered = false),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: _goBack,
                      borderRadius: BorderRadius.circular(20),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 150),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(
                            alpha: _hovered ? 0.78 : 0.42,
                          ),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(
                            color: Colors.white.withValues(
                              alpha: _hovered ? 0.45 : 0.18,
                            ),
                          ),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.arrow_back_ios_new_rounded,
                              color: Colors.white,
                              size: 16,
                            ),
                            SizedBox(width: 4),
                            Text(
                              '返回',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
