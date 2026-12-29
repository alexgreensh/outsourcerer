"""Report group interrupts to the load supervisor without taking over the tty."""
import os
import signal


def main():
    # macOS lacks sigwaitinfo. A second member of the group gets the same
    # terminal broadcast, but never a kill directed at the supervisor PID.
    signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT})
    signal.signal(signal.SIGQUIT, signal.SIG_IGN)
    os.write(1, b"R")
    while os.read(0, 1):
        if signal.SIGINT in signal.sigpending():
            signal.sigwait({signal.SIGINT})
            os.write(1, b"G")
        else:
            os.write(1, b"D")


if __name__ == "__main__":
    main()
