import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// Official Discord mobile spring constants (Reanimated springs, read from
/// the iOS bundle). Same units as Flutter: SpringDescription(mass, stiffness,
/// damping).
class DiscordSprings {
  DiscordSprings._();

  static const actionSheet =
      SpringDescription(mass: 0.5, stiffness: 240, damping: 17);
  static const modeChange =
      SpringDescription(mass: 0.5, stiffness: 320, damping: 30);
  static const drawer =
      SpringDescription(mass: 0.2, stiffness: 200, damping: 10);
  static const folder =
      SpringDescription(mass: 0.5, stiffness: 300, damping: 30);
  static const channelDetails =
      SpringDescription(mass: 1, stiffness: 300, damping: 30);
  static const onPress =
      SpringDescription(mass: 1, stiffness: 300, damping: 27);
  static const contextMenu =
      SpringDescription(mass: 0.3, stiffness: 200, damping: 20);
  static const uiShowHide =
      SpringDescription(mass: 0.4, stiffness: 150, damping: 60);
  static const speaking =
      SpringDescription(mass: 0.32, stiffness: 300, damping: 10);
}

/// Reanimated's default rest thresholds (restDisplacementThreshold 0.01,
/// restSpeedThreshold 2), so springs stop when the official ones do.
const Tolerance reanimatedRest = Tolerance(distance: 0.01, velocity: 2);

/// A 0→1 spring as a [Curve] plus the time it takes to settle, so springs can
/// drive widgets that only take (duration, curve): sheets, AnimatedContainer…
class SpringCurve extends Curve {
  final SpringDescription spring;
  final bool clampOvershoot;
  late final double settleSeconds = _settle();

  SpringCurve(this.spring, {this.clampOvershoot = false});

  SpringSimulation get _sim =>
      SpringSimulation(spring, 0, 1, 0, tolerance: reanimatedRest);

  double _settle() {
    final sim = _sim;
    var t = 0.0;
    while (t < 3 && !sim.isDone(t)) {
      t += 1 / 120;
    }
    return t.clamp(0.05, 3.0);
  }

  Duration get duration =>
      Duration(microseconds: (settleSeconds * 1e6).round());

  @override
  double transformInternal(double t) {
    final x = _sim.x(t * settleSeconds);
    return clampOvershoot ? x.clamp(0.0, 1.0) : x;
  }
}

final SpringCurve actionSheetCurve = SpringCurve(DiscordSprings.actionSheet);
final SpringCurve folderCurve = SpringCurve(DiscordSprings.folder);
final SpringCurve uiShowHideCurve = SpringCurve(DiscordSprings.uiShowHide);
final SpringCurve speakingCurve =
    SpringCurve(DiscordSprings.speaking, clampOvershoot: true);

/// Official sheet motion for showModalBottomSheet(sheetAnimationStyle: …).
final AnimationStyle discordSheetAnimation = AnimationStyle(
  curve: actionSheetCurve,
  duration: actionSheetCurve.duration,
  reverseCurve: Curves.easeInCubic,
  reverseDuration: const Duration(milliseconds: 200),
);

/// Drives [controller] to [target] with a spring, keeping fling [velocity]
/// (in controller units per second).
TickerFuture springTo(
  AnimationController controller,
  double target,
  SpringDescription spring, {
  double velocity = 0,
}) {
  final future = controller.animateWith(
    SpringSimulation(spring, controller.value, target, velocity,
        tolerance: reanimatedRest),
  );
  // The spring stops within the rest threshold of the target; land exactly on
  // it, or a panel stays a few pixels off its edge (visible sliver).
  future.then((_) {
    if (controller.value != target) controller.value = target;
  });
  return future;
}

/// Official iOS press feedback: scales down while pressed (ON_PRESS_SPRING),
/// no Material ripple. The 0.97 pressed scale is an estimate.
class DiscordPressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;

  const DiscordPressable({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = 0.97,
  });

  @override
  State<DiscordPressable> createState() => _DiscordPressableState();
}

class _DiscordPressableState extends State<DiscordPressable>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c =
      AnimationController.unbounded(vsync: this, value: 1);

  void _to(double v) => springTo(_c, v, DiscordSprings.onPress);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _to(widget.pressedScale),
      onTapUp: (_) => _to(1),
      onTapCancel: () => _to(1),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: AnimatedBuilder(
        animation: _c,
        builder: (_, child) => Transform.scale(scale: _c.value, child: child),
        child: widget.child,
      ),
    );
  }
}
