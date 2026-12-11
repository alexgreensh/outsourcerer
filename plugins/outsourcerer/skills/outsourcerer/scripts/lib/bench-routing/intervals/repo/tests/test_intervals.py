import sys, os, unittest
sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))
from intervals import merge


class T(unittest.TestCase):
    def test_overlap(self):
        self.assertEqual(merge([[1, 3], [2, 6], [8, 10]]), [[1, 6], [8, 10]])

    def test_touching(self):
        self.assertEqual(merge([[1, 2], [2, 4]]), [[1, 4]])

    def test_unsorted(self):
        self.assertEqual(merge([[5, 7], [1, 2], [6, 9]]), [[1, 2], [5, 9]])


if __name__ == "__main__":
    unittest.main()
