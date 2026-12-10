    // Reverse calls: the library asks the host something and waits. Register one handler
    // per call. It runs on the thread that serves the queue, so it must return quickly:
    // answer through the Responder, now or later from any thread. A call with no handler
    // is refused. These handlers set host().onReverseCall(...), so do not set both.

