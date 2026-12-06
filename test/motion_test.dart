import 'package:discord_bot_client/ui/theme/discord_motion.dart';
import 'package:flutter/physics.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('official springs settle at their target', () {
    for (final s in const [
      DiscordSprings.actionSheet,
      DiscordSprings.modeChange,
      DiscordSprings.drawer,
      DiscordSprings.folder,
      DiscordSprings.channelDetails,
      DiscordSprings.onPress,
      DiscordSprings.contextMenu,
      DiscordSprings.uiShowHide,
      DiscordSprings.speaking,
    ]) {
      final curve = SpringCurve(s);
      expect(curve.settleSeconds, lessThan(3));
      expect(curve.transform(0), 0);
      expect(curve.transform(1), 1);
      final sim = SpringSimulation(s, 0, 1, 0);
      expect(sim.x(curve.settleSeconds), closeTo(1, 0.02));
    }
  });
}
