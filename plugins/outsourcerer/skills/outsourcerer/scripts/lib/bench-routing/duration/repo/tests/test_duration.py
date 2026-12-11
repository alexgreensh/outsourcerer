import sys, os, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from duration import parse


class T(unittest.TestCase):
    def test_single(self):
        self.assertEqual(parse("45s"), 45)

    def test_compound(self):
        self.assertEqual(parse("1h30m"), 5400)
        self.assertEqual(parse("2h5m10s"), 7510)

    def test_bad(self):
        with self.assertRaises(ValueError):
            parse("1x")


if __name__ == "__main__":
    unittest.main()
