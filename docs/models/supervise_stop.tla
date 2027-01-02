--------------------------- MODULE supervise_stop ---------------------------
EXTENDS Naturals
CONSTANTS Fixed, Protected, Revised
VARIABLE x
\* Two incarnations of one PID, one request and one retry. Zero means absent.
\* Protected with Revised FALSE models the previous commit.
\* Both FALSE models the original race. Fixed alone models the first ticket fix.
Init == x = [gen |-> 1, outer |-> "boot", worker |-> FALSE, loop |-> FALSE,
             forking |-> FALSE, orphan |-> FALSE, retry |-> "none",
             seen |-> 0, request |-> 0, mark |-> 0, sent |-> FALSE,
             stray |-> FALSE, result |-> "none", clean |-> FALSE]
Live == x.outer = "live"
Visible == x.worker \/ x.loop
Start == /\ x.outer = "boot"
         /\ \/ /\ ~Fixed /\ ~x.loop
               /\ x' = [x EXCEPT !.loop = TRUE]
            \/ /\ \E l \in BOOLEAN :
                     x' = [x EXCEPT !.outer = "live", !.worker = ~Protected, !.forking = Protected,
                           !.loop = l \/ x.loop, !.mark = 0]
Withdrawn == x.stray /\ x.mark = 0
Fork == /\ x.forking
        /\ x' = [x EXCEPT !.forking = FALSE, !.worker = ~(Revised /\ Withdrawn),
                  !.orphan = Withdrawn /\ ~Revised]
Retry == /\ Protected /\ x.mark = x.gen /\ x.retry = "none"
         /\ x' = [x EXCEPT !.retry = IF Revised THEN "named" ELSE "silent"]
Observe == /\ Visible /\ x.seen = 0
           /\ x' = [x EXCEPT !.seen = x.gen]
Publish == /\ x.seen # 0 /\ x.request = 0
           /\ ~Fixed \/ (Live /\ x.seen = x.gen /\ ~(Protected /\ x.stray))
           /\ x' = [x EXCEPT !.request = x.seen, !.mark = x.seen]
Finish == /\ x.worker /\ x' = [x EXCEPT !.worker = FALSE]
Retire == /\ Live /\ ~x.worker /\ ~x.forking
          /\ x' = [x EXCEPT !.outer = "closing", !.loop = IF Fixed THEN FALSE ELSE x.loop,
                    !.result = IF Fixed /\ x.mark = x.gen THEN "stop" ELSE x.result,
                    !.mark = IF Fixed THEN 0 ELSE x.mark]
Signal == /\ x.outer # "done"
          /\ \E external \in BOOLEAN :
              /\ IF external THEN (Live \/ x.outer = "closing") /\ ~x.stray
                             ELSE ~Fixed /\ x.request # 0 /\ ~x.sent
              /\ x' = [x EXCEPT !.stray = x.stray \/ external,
                        !.sent = x.sent \/ ~external,
                        !.result = CASE Protected /\ x.request = x.gen -> x.result
                                      [] ~Protected /\ x.outer = "closing" -> "143"
                                      [] Protected /\ x.request # x.gen -> "fail"
                                      [] ~Protected /\ Live /\ ~Fixed /\ x.mark # 0 -> "stop"
                                      [] OTHER -> IF ~Live \/ x.result = "none" THEN "fail" ELSE x.result,
                        !.mark = IF ~Fixed /\ Live THEN 0 ELSE x.mark]
Leave == /\ x.outer = "closing"
         /\ x' = [x EXCEPT !.outer = "done", !.loop = FALSE,
                   !.clean = x.clean \/ (x.result = "stop" /\ x.request = x.gen)]
Reuse == /\ x.outer = "done" /\ x.gen = 1
         /\ x' = [x EXCEPT !.gen = 2, !.outer = "boot", !.result = "none", !.stray = FALSE]
Next == Start \/ Fork \/ Observe \/ Publish \/ Retry \/ Finish \/ Retire \/ Signal \/ Leave \/ Reuse
        \/ (x.outer = "done" /\ x.gen = 2 /\ UNCHANGED x)
Spec == Init /\ [][Next]_x /\ WF_x(Next)
NoOrphan == ~x.orphan
RetryVisible == x.retry # "silent"
NoFalseStop == x.result = "stop" => x.request = x.gen
ClosingSignal == ~(x.outer = "closing" /\ x.result = "143" /\ x.request = x.gen /\ x.stray)
NoStaleRequest == x.mark = 0 \/ (x.mark = x.gen /\ x.outer # "done")
CleanStop == (x.request # 0) ~> x.clean
=============================================================================
