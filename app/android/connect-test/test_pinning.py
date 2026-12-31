"""Offline checks for the Connect test harness. No live ADB or SDK calls."""
import unittest
from unittest.mock import Mock, patch

from run_cold import Emulator, guard


class PinningTests(unittest.TestCase):
    def setUp(self):
        self.properties = {
            'sys.boot_completed': '1', 'ro.kernel.qemu': '1',
            'ro.boot.qemu.avd_name': 'unum_test', 'ro.build.version.sdk': '36',
        }

    def device(self, serial='emulator-5588', transport='47', user='0'):
        device = Mock(serial=serial, transport=transport)
        device.shell.side_effect = lambda *args: user if args[0] == 'am' else self.properties[args[1]]
        return device

    def test_new_emulator_port_is_accepted(self):
        guard(self.device())

    def test_unpinned_or_physical_target_is_rejected_before_shell(self):
        for serial, transport in [('phone', '47'), ('emulator-5588', ''), ('emulator-5588', '0')]:
            device = self.device(serial, transport)
            with self.assertRaises(RuntimeError):
                guard(device)
            device.shell.assert_not_called()

    def test_wrong_profile_and_avd_are_rejected(self):
        with self.assertRaises(RuntimeError):
            guard(self.device(user='10'))
        for key in self.properties:
            with self.subTest(key=key), patch.dict(self.properties, {key: 'other'}):
                with self.assertRaises(RuntimeError):
                    guard(self.device())

    def test_transport_changed_while_guarding(self):
        with patch.object(Emulator, '_run', side_effect=[
                b'List of devices attached\nemulator-5588 device transport_id:47\n',
                b'unum_test\nOK\n', b'unum_test\nOK\n', b'emulator-5590\n']) as run:
            device = Emulator('adb', {})
            with self.assertRaisesRegex(RuntimeError, 'transport changed'):
                guard(device)
            run.assert_called_with('-t', '47', 'get-serialno')


if __name__ == '__main__':
    unittest.main()
