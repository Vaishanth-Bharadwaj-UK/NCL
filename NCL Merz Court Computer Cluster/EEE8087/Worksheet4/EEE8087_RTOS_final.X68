*------------------------------------------------------------------------------
* Title      : EEE8087 Real-Time Embedded Systems [RTOS Implementation]
* Written by : Vaishanth BHaradwaj (240405588)
* Date       : 10/12/2026
* Description: RTOS Programming Assignment (User Manual [RTOS_UM.pdf] included)
*------------------------------------------------------------------------------

;==============================================================================
; SYSTEM EQUATES & STRUCTURE OFFSETS
;==============================================================================

; System call trap & function codes (passed in D0)
sys         EQU     0               ; TRAP #0 vector
systim      EQU     0               ; Timer tick service ID
syscr       EQU     1               ; Create task (D1 = PC, D2 = SP)
sysdel      EQU     2               ; Delete calling task
syswtmx     EQU     3               ; Wait on mutex (D1 = mutex ID)
syssgmx     EQU     4               ; Signal mutex (D1 = mutex ID)
sysinmx     EQU     5               ; Initialise mutex (D1 = ID, D2 = 0/1)
syswttm     EQU     6               ; Wait on timer (D1 = ticks, 0 = yield)

; Return status codes (returned in D0)
err_ok      EQU     0               ; Success
err_fail    EQU     -1              ; Failure (TCB full or invalid ID)

; Memory map & kernel sizing
sysstk      EQU     $00009000       ; Supervisor stack pointer
idlestk     EQU     $00008C00       ; Idle task stack pointer
usrcode     EQU     $00001000       ; User Task 0 start address
usrdata     EQU     $00002000       ; Base address for user test variables
usrstk      EQU     $00008000       ; Task 0 initial stack pointer

ntcblst     EQU     8               ; Maximum user TCBs
nmutex      EQU     4               ; Number of system mutexes

; Task wait state flags (tcbwtype)
wt_none     EQU     0               ; Ready or free
wt_timer    EQU     1               ; Waiting on timer tick
wt_mutex    EQU     2               ; Waiting on mutex

; Memory-mapped I/O addresses
sevseg0     EQU     $00E00000       ; 7-segment digit 0 (leftmost)
sevseg1     EQU     $00E00002       ; 7-segment digit 1
sevseg2     EQU     $00E00004       ; 7-segment digit 2
sevseg3     EQU     $00E00006       ; 7-segment digit 3
sevseg4     EQU     $00E00008       ; 7-segment digit 4
sevseg5     EQU     $00E0000A       ; 7-segment digit 5
sevseg6     EQU     $00E0000C       ; 7-segment digit 6
sevseg7     EQU     $00E0000E       ; 7-segment digit 7 (rightmost)
led         EQU     $00E00010       ; 8-bit LEDs (Bit 0 = RH, Bit 7 = LH)
sw_perm     EQU     $00E00012       ; Toggle switches
sw          EQU     $00E00014       ; Pushbuttons (active-low)

; TCB field offsets (92 bytes per record)
tcbd0       EQU     0               ; Saved D0
tcbd1       EQU     4               ; Saved D1
tcbd2       EQU     8               ; Saved D2
tcbd3       EQU     12              ; Saved D3
tcbd4       EQU     16              ; Saved D4
tcbd5       EQU     20              ; Saved D5
tcbd6       EQU     24              ; Saved D6
tcbd7       EQU     28              ; Saved D7
tcba0       EQU     32              ; Saved A0
tcba1       EQU     36              ; Saved A1
tcba2       EQU     40              ; Saved A2
tcba3       EQU     44              ; Saved A3
tcba4       EQU     48              ; Saved A4
tcba5       EQU     52              ; Saved A5
tcba6       EQU     56              ; Saved A6
tcba7       EQU     60              ; Saved A7 (SP)
tcbsr       EQU     64              ; Saved SR
tcbpc       EQU     68              ; Saved PC
tcbnext     EQU     72              ; Next TCB pointer in queue
tcbused     EQU     76              ; 0 = free, 1 = allocated
tcbwtim     EQU     80              ; Wake-up tick target
tcbwtype    EQU     84              ; Wait state flag
tcbmid      EQU     88              ; Mutex ID being waited on
tcblen      EQU     92              ; Total TCB length in bytes

; Mutex control block offsets (4 bytes per record)
mtxval      EQU     0               ; 1 = unlocked, 0 = locked
mtxlen      EQU     4               ; Total mutex record length in bytes

;==============================================================================
; INTERRUPT VECTOR TABLE
;==============================================================================
            ORG     $00000000

            DC.L    sysstk          ; Initial supervisor SP
            DC.L    res             ; Reset vector

            ORG     $00000064
            DC.L    fltint          ; Level 1 autovector (timer IRQ)

            ORG     $00000080
            DC.L    flsint          ; TRAP #0 vector (system calls)

;==============================================================================
; KERNEL INITIALISATION
;==============================================================================
            ORG     $00000400

res:
            OR      #$0700,SR       ; Mask interrupts during setup
            MOVE.L  #sysstk,SP      ; Set supervisor stack pointer

            ; Clear kernel state variables
            MOVE.L  #0,rdytcb
            MOVE.L  #0,rdytail
            MOVE.L  #0,wttcb
            MOVE.L  #0,time
            MOVE.L  #0,id
            MOVE.L  #0,is_idle

            ; Mark all TCB slots as unused
            MOVE.L  #tcblst,A0
            MOVE.L  #ntcblst,D0
res_tcb_lp:
            MOVE.L  #0,tcbused(A0)
            MOVE.L  #0,tcbnext(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)
            ADD.L   #tcblen,A0
            SUB.L   #1,D0
            BNE     res_tcb_lp

            ; Initialise all mutexes to unlocked (1)
            MOVE.L  #mtxlst,A0
            MOVE.L  #nmutex,D0
res_mtx_lp:
            MOVE.L  #1,mtxval(A0)
            ADD.L   #mtxlen,A0
            SUB.L   #1,D0
            BNE     res_mtx_lp

            ; Initialise internal idle task TCB
            MOVE.L  #idletcb,A0
            BSR     clr_tcb_regs
            MOVE.L  #idle_task,tcbpc(A0)
            MOVE.L  #idlestk,tcba7(A0)
            MOVE.L  #$2000,tcbsr(A0)
            MOVE.L  #1,tcbused(A0)
            MOVE.L  A0,tcbnext(A0)

            ; Create User Task 0 in first TCB slot
            MOVE.L  #tcblst,A0
            BSR     clr_tcb_regs
            MOVE.L  #usrcode,tcbpc(A0)
            MOVE.L  #usrstk,tcba7(A0)
            MOVE.L  #$2000,tcbsr(A0)
            MOVE.L  #1,tcbused(A0)
            MOVE.L  A0,tcbnext(A0)
            MOVE.L  A0,rdytcb
            MOVE.L  A0,rdytail

            BRA     disp

;==============================================================================
; FIRST-LEVEL INTERRUPT HANDLER
;==============================================================================

; Timer interrupt entry
fltint:
            OR      #$0700,SR
            MOVE.L  D0,d0sav
            MOVE.L  #systim,id
            BRA     fl1

; System call trap entry
flsint:
            OR      #$0700,SR
            MOVE.L  D0,d0sav
            MOVE.L  D0,id
            BRA     fl1

; Save interrupted task registers into its TCB
fl1:
            MOVE.L  A0,a0sav

            MOVE.L  is_idle,D0
            BEQ     fl_user_tcb
            MOVE.L  #idletcb,A0
            BRA     fl_save_ctx

fl_user_tcb:
            MOVE.L  rdytcb,A0

fl_save_ctx:
            MOVE.L  d0sav,D0
            MOVE.L  D0,tcbd0(A0)
            MOVE.L  D1,tcbd1(A0)
            MOVE.L  D2,tcbd2(A0)
            MOVE.L  D3,tcbd3(A0)
            MOVE.L  D4,tcbd4(A0)
            MOVE.L  D5,tcbd5(A0)
            MOVE.L  D6,tcbd6(A0)
            MOVE.L  D7,tcbd7(A0)

            MOVE.L  a0sav,D0
            MOVE.L  D0,tcba0(A0)
            MOVE.L  A1,tcba1(A0)
            MOVE.L  A2,tcba2(A0)
            MOVE.L  A3,tcba3(A0)
            MOVE.L  A4,tcba4(A0)
            MOVE.L  A5,tcba5(A0)
            MOVE.L  A6,tcba6(A0)

            ; Extract SR and PC from exception stack frame
            MOVE.L  #0,D0
            MOVE.W  (SP),D0
            ADD.L   #2,SP
            MOVE.L  D0,tcbsr(A0)

            MOVE.L  (SP),D0
            ADD.L   #4,SP
            MOVE.L  D0,tcbpc(A0)

            MOVE.L  A7,tcba7(A0)
            MOVE.L  #sysstk,SP

;==============================================================================
; KERNEL SERVICE ROUTINES
;==============================================================================
serv:
            MOVE.L  id,D0
            CMP.L   #systim,D0
            BEQ     srv_timer
            CMP.L   #syscr,D0
            BEQ     srv_create
            CMP.L   #sysdel,D0
            BEQ     srv_delete
            CMP.L   #syswtmx,D0
            BEQ     srv_wt_mtx
            CMP.L   #syssgmx,D0
            BEQ     srv_sg_mtx
            CMP.L   #sysinmx,D0
            BEQ     srv_in_mtx
            CMP.L   #syswttm,D0
            BEQ     srv_wt_tim

            ; Invalid syscall code
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched
            MOVE.L  #err_fail,tcbd0(A0)
            BRA     sched

; Service 0: Timer tick - wake expired sleepers and rotate ready queue
srv_timer:
            MOVE.L  time,D0
            ADD.L   #1,D0
            MOVE.L  D0,time

            MOVE.L  #0,A1           ; Predecessor pointer
            MOVE.L  wttcb,A0        ; Current wait node

tm_scan_lp:
            CMP.L   #0,A0
            BEQ     tm_scan_done

            MOVE.L  tcbnext(A0),A2

            MOVE.L  tcbwtype(A0),D1
            CMP.L   #wt_timer,D1
            BNE     tm_next_node

            MOVE.L  time,D1
            SUB.L   tcbwtim(A0),D1
            BMI     tm_next_node

            ; Timer expired: unlink from wait queue and re-queue to ready
            CMP.L   #0,A1
            BNE     tm_unlink_mid
            MOVE.L  A2,wttcb
            BRA     tm_requeue

tm_unlink_mid:
            MOVE.L  A2,tcbnext(A1)

tm_requeue:
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            BSR     enq_ready
            MOVE.L  A2,A0
            BRA     tm_scan_lp

tm_next_node:
            MOVE.L  A0,A1
            MOVE.L  A2,A0
            BRA     tm_scan_lp

tm_scan_done:
            MOVE.L  is_idle,D0
            BNE     sched
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched
            MOVE.L  A0,rdytail
            MOVE.L  tcbnext(A0),rdytcb
            BRA     sched

; Service 1: Create task (D1 = start PC, D2 = stack pointer)
srv_create:
            MOVE.L  rdytcb,A3

            MOVE.L  #tcblst,A0
            MOVE.L  #ntcblst,D0
cr_find_lp:
            MOVE.L  tcbused(A0),D3
            BEQ     cr_found
            ADD.L   #tcblen,A0
            SUB.L   #1,D0
            BNE     cr_find_lp

            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

cr_found:
            BSR     clr_tcb_regs
            MOVE.L  tcbd1(A3),tcbpc(A0)
            MOVE.L  tcbd2(A3),tcba7(A0)
            MOVE.L  #$2000,tcbsr(A0)
            MOVE.L  #1,tcbused(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)

            BSR     enq_ready
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

; Service 2: Delete calling task
srv_delete:
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched

            BSR     deq_ready_head

            MOVE.L  #0,tcbused(A0)
            MOVE.L  #0,tcbnext(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)

            BRA     sched

; Service 3: Wait on mutex (D1 = mutex ID)
srv_wt_mtx:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1

            BMI     wtmx_bad_id
            CMP.L   #nmutex,D1
            BPL     wtmx_bad_id

            MOVE.L  #mtxlst,A1
            MOVE.L  D1,D2
            LSL.L   #2,D2
            ADD.L   D2,A1

            MOVE.L  mtxval(A1),D2
            BEQ     wtmx_block

            MOVE.L  #0,mtxval(A1)
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

wtmx_block:
            MOVE.L  #err_ok,tcbd0(A3)
            BSR     deq_ready_head
            MOVE.L  #wt_mutex,tcbwtype(A3)
            MOVE.L  D1,tcbmid(A3)
            MOVE.L  A3,A0
            BSR     enq_wait
            BRA     sched

wtmx_bad_id:
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

; Service 4: Signal mutex (D1 = mutex ID)
srv_sg_mtx:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1

            BMI     sgmx_bad_id
            CMP.L   #nmutex,D1
            BPL     sgmx_bad_id

            MOVE.L  #mtxlst,A2
            MOVE.L  D1,D2
            LSL.L   #2,D2
            ADD.L   D2,A2

            MOVE.L  #0,A1
            MOVE.L  wttcb,A0

sgmx_scan_lp:
            CMP.L   #0,A0
            BEQ     sgmx_none_wt

            MOVE.L  tcbwtype(A0),D2
            CMP.L   #wt_mutex,D2
            BNE     sgmx_next

            MOVE.L  tcbmid(A0),D2
            CMP.L   D1,D2
            BEQ     sgmx_wake_task

sgmx_next:
            MOVE.L  A0,A1
            MOVE.L  tcbnext(A0),A0
            BRA     sgmx_scan_lp

sgmx_wake_task:
            MOVE.L  tcbnext(A0),D2
            CMP.L   #0,A1
            BNE     sgmx_unlink_mid
            MOVE.L  D2,wttcb
            BRA     sgmx_to_ready

sgmx_unlink_mid:
            MOVE.L  D2,tcbnext(A1)

sgmx_to_ready:
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbmid(A0)
            BSR     enq_ready
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

sgmx_none_wt:
            MOVE.L  #1,mtxval(A2)
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

sgmx_bad_id:
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

; Service 5: Initialise mutex (D1 = ID, D2 = 0 or 1)
srv_in_mtx:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1
            MOVE.L  tcbd2(A3),D2

            BMI     inmx_fail
            CMP.L   #nmutex,D1
            BPL     inmx_fail

            CMP.L   #0,D2
            BEQ     inmx_valid
            CMP.L   #1,D2
            BNE     inmx_fail

inmx_valid:
            MOVE.L  #mtxlst,A1
            MOVE.L  D1,D3
            LSL.L   #2,D3
            ADD.L   D3,A1
            MOVE.L  D2,mtxval(A1)

            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

inmx_fail:
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

; Service 6: Wait on timer (D1 = ticks, 0 = yield)
srv_wt_tim:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1
            MOVE.L  #err_ok,tcbd0(A3)

            CMP.L   #0,D1
            BEQ     wttm_yield

            MOVE.L  time,D2
            ADD.L   D1,D2
            MOVE.L  D2,tcbwtim(A3)
            MOVE.L  #wt_timer,tcbwtype(A3)

            BSR     deq_ready_head
            MOVE.L  A3,A0
            BSR     enq_wait
            BRA     sched

wttm_yield:
            MOVE.L  A3,rdytail
            MOVE.L  tcbnext(A3),rdytcb
            BRA     sched

;==============================================================================
; QUEUE MANAGEMENT & DISPATCHER
;==============================================================================

; Append TCB (A0) to circular ready queue
enq_ready:
            MOVE.L  rdytcb,D0
            BNE     enqr_nonempty

            MOVE.L  A0,rdytcb
            MOVE.L  A0,rdytail
            MOVE.L  A0,tcbnext(A0)
            RTS

enqr_nonempty:
            MOVE.L  rdytail,A4
            MOVE.L  D0,tcbnext(A0)
            MOVE.L  A0,tcbnext(A4)
            MOVE.L  A0,rdytail
            RTS

; Remove head node from circular ready queue
deq_ready_head:
            MOVE.L  rdytcb,A4
            CMP.L   #0,A4
            BEQ     deqr_done

            MOVE.L  tcbnext(A4),A5
            CMP.L   A4,A5
            BNE     deqr_multi

            MOVE.L  #0,rdytcb
            MOVE.L  #0,rdytail
            MOVE.L  #0,tcbnext(A4)
            RTS

deqr_multi:
            MOVE.L  rdytail,A6
            MOVE.L  A5,tcbnext(A6)
            MOVE.L  A5,rdytcb
            MOVE.L  #0,tcbnext(A4)
deqr_done:
            RTS

; Append TCB (A0) to linear wait queue
enq_wait:
            MOVE.L  #0,tcbnext(A0)
            MOVE.L  wttcb,A4
            CMP.L   #0,A4
            BNE     enqw_find_tail
            MOVE.L  A0,wttcb
            RTS

enqw_find_tail:
            MOVE.L  tcbnext(A4),D0
            BEQ     enqw_attach
            MOVE.L  D0,A4
            BRA     enqw_find_tail

enqw_attach:
            MOVE.L  A0,tcbnext(A4)
            RTS

; Clear saved registers D0-D7 and A0-A6 in TCB (A0)
clr_tcb_regs:
            MOVE.L  #0,tcbd0(A0)
            MOVE.L  #0,tcbd1(A0)
            MOVE.L  #0,tcbd2(A0)
            MOVE.L  #0,tcbd3(A0)
            MOVE.L  #0,tcbd4(A0)
            MOVE.L  #0,tcbd5(A0)
            MOVE.L  #0,tcbd6(A0)
            MOVE.L  #0,tcbd7(A0)
            MOVE.L  #0,tcba0(A0)
            MOVE.L  #0,tcba1(A0)
            MOVE.L  #0,tcba2(A0)
            MOVE.L  #0,tcba3(A0)
            MOVE.L  #0,tcba4(A0)
            MOVE.L  #0,tcba5(A0)
            MOVE.L  #0,tcba6(A0)
            RTS

; Select next ready task (or idle task) and restore context via RTE
sched:
            MOVE.L  rdytcb,D0
            BEQ     sched_idle
            MOVE.L  #0,is_idle
            BRA     disp

sched_idle:
            MOVE.L  #1,is_idle
            BRA     disp

disp:
            MOVE.L  is_idle,D0
            BEQ     disp_user
            MOVE.L  #idletcb,A0
            BRA     disp_restore

disp_user:
            MOVE.L  rdytcb,A0

disp_restore:
            MOVE.L  tcbd1(A0),D1
            MOVE.L  tcbd2(A0),D2
            MOVE.L  tcbd3(A0),D3
            MOVE.L  tcbd4(A0),D4
            MOVE.L  tcbd5(A0),D5
            MOVE.L  tcbd6(A0),D6
            MOVE.L  tcbd7(A0),D7
            MOVE.L  tcba1(A0),A1
            MOVE.L  tcba2(A0),A2
            MOVE.L  tcba3(A0),A3
            MOVE.L  tcba4(A0),A4
            MOVE.L  tcba5(A0),A5
            MOVE.L  tcba6(A0),A6

            MOVE.L  tcba7(A0),A7

            SUB.L   #4,SP
            MOVE.L  tcbpc(A0),D0
            MOVE.L  D0,(SP)

            SUB.L   #2,SP
            MOVE.L  tcbsr(A0),D0
            MOVE.W  D0,(SP)

            MOVE.L  tcbd0(A0),D0
            MOVE.L  tcba0(A0),A0

            RTE

idle_task:
            BRA     idle_task

;==============================================================================
; USER TEST APPLICATIONS (Auto-IRQ 1 set to 100ms)
;==============================================================================
            ORG     usrcode

start_usr:
           BRA     prog1           ; Test 1: Stopwatch
;           BRA     prog2           ; Test 2: Radiation monitor
;           BRA     prog3           ; Test 3: Task creation & deletion

; Display D0 (0..99) in decimal on sevseg6 (tens) and sevseg7 (units)
disp_2dec:
            MOVE.L  D1,-(SP)
            MOVE.L  D2,-(SP)
            MOVE.L  A0,-(SP)

            MOVE.L  #0,D1
d2d_tens_lp:
            CMP.L   #10,D0
            BMI     d2d_tens_done
            SUB.L   #10,D0
            ADD.L   #1,D1
            BRA     d2d_tens_lp

d2d_tens_done:
            MOVE.L  #kseg,A0
            ADD.L   D0,A0
            MOVE.B  (A0),sevseg7

            CMP.L   #0,D1
            BEQ     d2d_blank
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg6
            BRA     d2d_exit

d2d_blank:
            MOVE.B  #$00,sevseg6

d2d_exit:
            MOVE.L  (SP)+,A0
            MOVE.L  (SP)+,D2
            MOVE.L  (SP)+,D1
            RTS

;******************************************************************************
; TEST 1: STOPWATCH (prog1)
; Button 0: Start/Pause toggle | Button 1: Stop & Reset
;******************************************************************************
prog1:
            MOVE.B  #$00,sevseg0
            MOVE.B  #$00,sevseg1
            MOVE.B  #$00,sevseg2
            MOVE.B  #$00,sevseg3
            MOVE.B  #$00,sevseg4
            MOVE.B  #$00,sevseg5

            MOVE.L  #0,p1_running
            MOVE.L  #0,p1_secs
            MOVE.L  #0,D0
            BSR     disp_2dec

            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p1_t1,D1       ; D1 = task entry point
            MOVE.L  #$00007000,D2   ; D2 = task stack top
            TRAP    #sys            ; Invoke OS trap #0

p1_t0_loop:
            MOVE.L  p1_secs,D0
            BSR     disp_2dec

            MOVE.L  p1_running,D0
            BNE     p1_t0_run

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #0,D1           ; D1 = 0 ticks (yield CPU immediately)
            TRAP    #sys            ; Invoke OS trap #0
            BRA     p1_t0_loop

p1_t0_run:
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #10,D1          ; D1 = 10 ticks (1.0s at 100ms/tick)
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p1_running,D0
            BEQ     p1_t0_loop

            MOVE.L  p1_secs,D0
            ADD.L   #1,D0
            CMP.L   #100,D0
            BMI     p1_t0_save
            MOVE.L  #0,D0
p1_t0_save:
            MOVE.L  D0,p1_secs
            BRA     p1_t0_loop

; Switch scanning task
p1_t1:
            MOVE.L  #$000000FF,D4

p1_t1_poll:
            MOVE.B  sw,D0
            AND.L   #$000000FF,D0

            ; Detect falling edge (1 -> 0)
            MOVE.L  D0,D1
            NOT.L   D1
            AND.L   D4,D1
            MOVE.L  D0,D4

            ; Button 0: Toggle running state
            MOVE.L  D1,D2
            AND.L   #$01,D2
            BEQ     p1_chk_btn1
            MOVE.L  p1_running,D2
            EOR.L   #$01,D2
            MOVE.L  D2,p1_running

p1_chk_btn1:
            ; Button 1: Reset stopwatch
            MOVE.L  D1,D2
            AND.L   #$02,D2
            BEQ     p1_t1_poll
            MOVE.L  #0,p1_running
            MOVE.L  #0,p1_secs
            MOVE.L  #0,D0
            BSR     disp_2dec
            BRA     p1_t1_poll

;******************************************************************************
; TEST 2: RADIATION MONITOR (prog2)
; Displays threshold on sevseg4..7; LED 0 = threshold exceeded; LED 7 = error
;******************************************************************************
p2_crit     EQU     $00002000

prog2:
            MOVE.B  #$00,sevseg0
            MOVE.B  #$00,sevseg1
            MOVE.B  #$00,sevseg2
            MOVE.B  #$00,sevseg3
            MOVE.B  #$00,sevseg4
            MOVE.B  #$00,sevseg5
            MOVE.B  #$00,sevseg6
            MOVE.B  #$00,sevseg7
            MOVE.B  #$00,led

            MOVE.L  #p2_crit,D0
            BSR     p2_disp_right4

            MOVE.L  #0,p2_a
            MOVE.L  #0,p2_b
            MOVE.L  #0,p2_c

            MOVE.L  #sysinmx,D0     ; Syscall 5: initialise mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            MOVE.L  #1,D2           ; D2 = 1 (initially unlocked)
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p2_t1,D1       ; D1 = Detector B entry point
            MOVE.L  #$00007000,D2   ; D2 = Detector B stack top
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p2_t2,D1       ; D1 = 8s checker entry point
            MOVE.L  #$00006000,D2   ; D2 = 8s checker stack top
            TRAP    #sys            ; Invoke OS trap #0

; Detector A task
p2_t0_loop:
            MOVE.L  p2_a,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_a

; Fault injection: comment out the 6 mutex lines below to test race condition
            MOVE.L  #syswtmx,D0     ; Syscall 3: wait/lock mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p2_c,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_c

            MOVE.L  #syssgmx,D0     ; Syscall 4: signal/unlock mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p2_c,D0
            CMP.L   #p2_crit,D0
            BLS     p2_t0_loop
            OR.B    #$01,led
            BRA     p2_t0_loop

; Detector B task
p2_t1:
            MOVE.L  p2_b,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_b

; Fault injection: comment out the 6 mutex lines below to test race condition
            MOVE.L  #syswtmx,D0     ; Syscall 3: wait/lock mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p2_c,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_c

            MOVE.L  #syssgmx,D0     ; Syscall 4: signal/unlock mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p2_c,D0
            CMP.L   #p2_crit,D0
            BLS     p2_t1
            OR.B    #$01,led
            BRA     p2_t1

; 8-second integrity verification task
p2_t2:
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #80,D1          ; D1 = 80 ticks (8.0s at 100ms/tick)
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  #syswtmx,D0     ; Syscall 3: lock mutex before reading counts
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  p2_a,D1
            ADD.L   p2_b,D1
            SUB.L   p2_c,D1
            CMP.L   #2,D1
            BLE     p2_t2_ok
            OR.B    #$80,led

p2_t2_ok:
            MOVE.L  #syssgmx,D0     ; Syscall 4: unlock mutex
            MOVE.L  #0,D1           ; D1 = mutex ID 0
            TRAP    #sys            ; Invoke OS trap #0

            MOVE.L  #sysdel,D0      ; Syscall 2: delete calling task
            TRAP    #sys            ; Invoke OS trap #0

; Display 16-bit hex value in D0 on sevseg4..sevseg7
p2_disp_right4:
            MOVE.L  D0,D1
            AND.L   #$0F,D1
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg7

            MOVE.L  D0,D1
            LSR.L   #4,D1
            AND.L   #$0F,D1
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg6

            MOVE.L  D0,D1
            LSR.L   #8,D1
            AND.L   #$0F,D1
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg5

            MOVE.L  D0,D1
            LSR.L   #8,D1
            LSR.L   #4,D1
            AND.L   #$0F,D1
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg4
            RTS

;******************************************************************************
; TEST 3: TASK DELETION & TCB RECYCLING (prog3)
; sevseg0 = phase ('1','2','E') | sevseg1 = active tasks | sevseg7 = counter
;******************************************************************************
prog3:
            MOVE.B  #$00,sevseg0
            MOVE.B  #$00,sevseg1
            MOVE.B  #$00,sevseg2
            MOVE.B  #$00,sevseg3
            MOVE.B  #$00,sevseg4
            MOVE.B  #$00,sevseg5
            MOVE.B  #$00,sevseg6
            MOVE.B  #$00,sevseg7
            MOVE.B  #$00,led

            MOVE.L  #0,p3_done
            MOVE.L  #1,p3_tcb_cnt
            MOVE.B  #$06,sevseg0    ; Phase 1
            BSR     p3_disp_cnt

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #25,D1          ; D1 = 25 ticks (2.5s pause)
            TRAP    #sys            ; Invoke OS trap #0

            ; Spawn heartbeat task
            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p3_heartbeat,D1 ; D1 = heartbeat entry point
            MOVE.L  #$00007000,D2   ; D2 = heartbeat stack top
            TRAP    #sys            ; Invoke OS trap #0
            ADD.L   #1,p3_tcb_cnt
            BSR     p3_disp_cnt

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #25,D1          ; D1 = 25 ticks (2.5s pause)
            TRAP    #sys            ; Invoke OS trap #0

            ; Spawn worker task
            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p3_worker,D1   ; D1 = worker entry point
            MOVE.L  #$00006800,D2   ; D2 = worker stack top
            TRAP    #sys            ; Invoke OS trap #0
            ADD.L   #1,p3_tcb_cnt
            BSR     p3_disp_cnt

            ; Wait for worker task completion
p3_wait_wrk:
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #5,D1           ; D1 = 5 ticks (0.5s poll interval)
            TRAP    #sys            ; Invoke OS trap #0
            MOVE.L  p3_done,D0
            BEQ     p3_wait_wrk

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #10,D1          ; D1 = 10 ticks (1.0s settle delay)
            TRAP    #sys            ; Invoke OS trap #0
            SUB.L   #1,p3_tcb_cnt
            MOVE.B  #$5B,sevseg0    ; Phase 2
            BSR     p3_disp_cnt

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #30,D1          ; D1 = 30 ticks (3.0s pause)
            TRAP    #sys            ; Invoke OS trap #0

            ; Spawn 6 dummy tasks to fill all 8 TCB slots
            MOVE.L  #6,D4
            MOVE.L  #$00006000,D5
p3_fill_lp:
            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p3_dummy,D1    ; D1 = dummy task entry point
            MOVE.L  D5,D2           ; D2 = current dummy stack top
            TRAP    #sys            ; Invoke OS trap #0
            CMP.L   #err_ok,D0
            BNE     p3_err_ind
            ADD.L   #1,p3_tcb_cnt
            BSR     p3_disp_cnt

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #20,D1          ; D1 = 20 ticks (2.0s pause)
            TRAP    #sys            ; Invoke OS trap #0

            SUB.L   #$00000200,D5
            SUB.L   #1,D4
            BNE     p3_fill_lp

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #25,D1          ; D1 = 25 ticks (2.5s pause)
            TRAP    #sys            ; Invoke OS trap #0

            ; Verify 9th task creation fails cleanly when TCB pool is full
            MOVE.L  #syscr,D0       ; Syscall 1: create task
            MOVE.L  #p3_dummy,D1    ; D1 = dummy task entry point
            MOVE.L  #$00005000,D2   ; D2 = stack top for rejected 9th task
            TRAP    #sys            ; Invoke OS trap #0
            CMP.L   #err_fail,D0
            BNE     p3_err_ind

            OR.B    #$01,led
            MOVE.B  #$79,sevseg0    ; 'E'
            BSR     p3_disp_cnt

p3_t0_idle:
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #10,D1          ; D1 = 10 ticks (1.0s idle sleep)
            TRAP    #sys            ; Invoke OS trap #0
            BRA     p3_t0_idle

p3_err_ind:
            OR.B    #$40,led
            BRA     p3_t0_idle

p3_disp_cnt:
            MOVE.L  p3_tcb_cnt,D0
            AND.L   #$0F,D0
            MOVE.L  #kseg,A0
            ADD.L   D0,A0
            MOVE.B  (A0),sevseg1
            RTS

p3_worker:
            MOVE.L  #1,D3
p3_wrk_lp:
            MOVE.L  #kseg,A0
            ADD.L   D3,A0
            MOVE.B  (A0),sevseg7

            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #20,D1          ; D1 = 20 ticks (2.0s per count)
            TRAP    #sys            ; Invoke OS trap #0

            ADD.L   #1,D3
            CMP.L   #6,D3
            BNE     p3_wrk_lp

            MOVE.B  #$00,sevseg7
            MOVE.L  #1,p3_done
            MOVE.L  #sysdel,D0      ; Syscall 2: delete calling task
            TRAP    #sys            ; Invoke OS trap #0

p3_heartbeat:
            EOR.B   #$80,led
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #5,D1           ; D1 = 5 ticks (0.5s blink rate)
            TRAP    #sys            ; Invoke OS trap #0
            BRA     p3_heartbeat

p3_dummy:
            MOVE.L  #syswttm,D0     ; Syscall 6: wait on timer
            MOVE.L  #50,D1          ; D1 = 50 ticks (5.0s sleep)
            TRAP    #sys            ; Invoke OS trap #0
            BRA     p3_dummy

;==============================================================================
; LOOK-UP TABLES & DATA STORAGE
;==============================================================================

; 7-segment display encoding table (0-F)
kseg:
            DC.B    $3F             ; 0
            DC.B    $06             ; 1
            DC.B    $5B             ; 2
            DC.B    $4F             ; 3
            DC.B    $66             ; 4
            DC.B    $6D             ; 5
            DC.B    $7D             ; 6
            DC.B    $07             ; 7
            DC.B    $7F             ; 8
            DC.B    $67             ; 9
            DC.B    $77             ; A
            DC.B    $7C             ; b
            DC.B    $39             ; C
            DC.B    $5E             ; d
            DC.B    $79             ; E
            DC.B    $71             ; F
            DS.L    0

; Test application variables
            ORG     usrdata
p1_running  DS.L    1               ; $00002000: Stopwatch state (0/1)
p1_secs     DS.L    1               ; $00002004: Stopwatch seconds (0..99)

            ORG     $00002010
p2_a        DS.L    1               ; $00002010: Detector A count
p2_b        DS.L    1               ; $00002014: Detector B count
p2_c        DS.L    1               ; $00002018: Shared combined count

            ORG     $00002020
p3_done     DS.L    1               ; $00002020: Worker completion flag
p3_tcb_cnt  DS.L    1               ; $00002024: Active task count

; RTOS kernel data structures
            ORG     $00002100
            DS.L    0
tcblst      DS.B    tcblen*ntcblst  ; User TCB pool
idletcb     DS.B    tcblen          ; Idle task TCB
mtxlst      DS.B    mtxlen*nmutex   ; Mutex control blocks
rdytcb      DS.L    1               ; Ready list head pointer
rdytail     DS.L    1               ; Ready list tail pointer
wttcb       DS.L    1               ; Wait list head pointer
a0sav       DS.L    1               ; Saved A0 during FLIH
d0sav       DS.L    1               ; Saved D0 during FLIH
id          DS.L    1               ; Current service ID
time        DS.L    1               ; System tick counter
is_idle     DS.L    1               ; Idle state flag

            END     res
*~Font name~Courier New~
*~Font size~10~
*~Tab type~1~
*~Tab size~4~
