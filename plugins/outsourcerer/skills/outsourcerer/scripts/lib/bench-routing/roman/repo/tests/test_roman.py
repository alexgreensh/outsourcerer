import sys, os, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from roman import to_int


class T(unittest.TestCase):
    def test_additive(self):
        self.assertEqual(to_int("XVI"), 16)

    def test_subtractive(self):
        self.assertEqual(to_int("IV"), 4)
        self.assertEqual(to_int("XL"), 40)

    def test_year(self):
        self.assertEqual(to_int("MCMXCIV"), 1994)


if __name__ == "__main__":
    unittest.main()
