*------------------------------------------------------------------------------
* Title      : EEE8087 Real-Time Operating System (RTOS) & Test Suite
* Written by : [Student 1 Name (ID)], [Student 2 Name (ID)], [Student 3 Name (ID)]
* Date       : January 2027
* Description: Pre-emptive, time-slicing RTOS for the Motorola 68000 (EASy68K).
*              Features O(1) circular round-robin scheduling, hardware timer
*              pre-emption, multi-instance mutexes, dynamic task creation and
*              deletion, and three integrated test applications with pinned
*              RAM variables starting at $00002000 for live inspection.
*------------------------------------------------------------------------------

;==============================================================================
; SYSTEM CONSTANTS & EQUATES
;==============================================================================

; --- System Call Trap & Function Identifiers (passed in D0) ---
sys         EQU     0               ; System call trap vector (TRAP #0)
systim      EQU     0               ; Internal ID 0: Hardware Timer Interrupt
syscr       EQU     1               ; Function 1: Create task (D1=PC, D2=SP)
sysdel      EQU     2               ; Function 2: Delete calling task
syswtmx     EQU     3               ; Function 3: Wait on mutex (D1=Mutex ID)
syssgmx     EQU     4               ; Function 4: Signal mutex (D1=Mutex ID)
sysinmx     EQU     5               ; Function 5: Initialise mutex (D1=ID, D2=Val)
syswttm     EQU     6               ; Function 6: Wait on timer (D1=Ticks)

; --- Return Status Codes (returned in D0) ---
err_ok      EQU     0               ; System call succeeded
err_fail    EQU     -1              ; System call failed (full TCBs / bad param)

; --- Memory Map & System Sizing Constants ---
sysstk      EQU     $00009000       ; Supervisor kernel stack pointer (above user RAM)
idlestk     EQU     $00008C00       ; Private stack top for internal Idle Task
usrcode     EQU     $00001000       ; Start address of User Task 0 (T0)
usrdata     EQU     $00002000       ; Pinned base address for testable user variables
usrstk      EQU     $00008000       ; Default top-of-stack for User Task 0

ntcblst     EQU     8               ; Maximum number of concurrent user TCBs
nmutex      EQU     4               ; Number of available system mutexes

; --- Wait Reason Flags (stored in tcbwtype) ---
wt_none     EQU     0               ; Task is Ready or Unused
wt_timer    EQU     1               ; Task is waiting for timer expiry
wt_mutex    EQU     2               ; Task is waiting on a mutex

; --- Hardware Memory-Mapped I/O Addresses (EASy68K Peripherals) ---
sevseg0     EQU     $00E00000       ; 7-Segment Digit 0 (Leftmost)
sevseg1     EQU     $00E00002       ; 7-Segment Digit 1
sevseg2     EQU     $00E00004       ; 7-Segment Digit 2
sevseg3     EQU     $00E00006       ; 7-Segment Digit 3
sevseg4     EQU     $00E00008       ; 7-Segment Digit 4
sevseg5     EQU     $00E0000A       ; 7-Segment Digit 5
sevseg6     EQU     $00E0000C       ; 7-Segment Digit 6 (Tens)
sevseg7     EQU     $00E0000E       ; 7-Segment Digit 7 (Rightmost / Units)
led         EQU     $00E00010       ; 8-bit LED array (Bit 0 = RH, Bit 7 = LH)
sw_perm     EQU     $00E00012       ; 8-bit Toggle switches
sw          EQU     $00E00014       ; 8-bit Push-button switches (Active-LOW)

;==============================================================================
; DATA STRUCTURE OFFSETS (PURE EQUATES PREVENT ORG MISALIGNMENT)
;==============================================================================

; --- Task Control Block (TCB) Record Offsets (92 bytes = $5C per TCB) ---
tcbd0       EQU     0               ; Saved Data Register D0
tcbd1       EQU     4               ; Saved Data Register D1
tcbd2       EQU     8               ; Saved Data Register D2
tcbd3       EQU     12              ; Saved Data Register D3
tcbd4       EQU     16              ; Saved Data Register D4
tcbd5       EQU     20              ; Saved Data Register D5
tcbd6       EQU     24              ; Saved Data Register D6
tcbd7       EQU     28              ; Saved Data Register D7
tcba0       EQU     32              ; Saved Address Register A0
tcba1       EQU     36              ; Saved Address Register A1
tcba2       EQU     40              ; Saved Address Register A2
tcba3       EQU     44              ; Saved Address Register A3
tcba4       EQU     48              ; Saved Address Register A4
tcba5       EQU     52              ; Saved Address Register A5
tcba6       EQU     56              ; Saved Address Register A6
tcba7       EQU     60              ; Saved Stack Pointer (A7 / SP)
tcbsr       EQU     64              ; Saved Status Register (16-bit in low word)
tcbpc       EQU     68              ; Saved Program Counter (32-bit address)
tcbnext     EQU     72              ; Pointer to next TCB in Ready or Wait list
tcbused     EQU     76              ; Allocation flag: 0 = Free, 1 = In Use
tcbwtim     EQU     80              ; Target system tick count for timer wake-up
tcbwtype    EQU     84              ; Wait state type (wt_none / wt_timer / wt_mutex)
tcbmid      EQU     88              ; Mutex ID being waited on (if wt_mutex)
tcblen      EQU     92              ; Total length of one TCB record in bytes

; --- Mutex Control Block Offsets (4 bytes per Mutex) ---
mtxval      EQU     0               ; Mutex state: 1 = Unlocked/Available, 0 = Locked
mtxlen      EQU     4               ; Total length of one Mutex record in bytes

;==============================================================================
; INTERRUPT VECTOR TABLE (LOW MEMORY)
;==============================================================================
            ORG     $00000000

            DC.L    sysstk          ; $00: Initial Supervisor Stack Pointer
            DC.L    res             ; $04: Initial Program Counter (Reset Vector)

            ORG     $00000064
            DC.L    fltint          ; $64: Level 1 Autovector (Hardware Timer)

            ORG     $00000080
            DC.L    flsint          ; $80: TRAP #0 Vector (RTOS System Calls)

;==============================================================================
; RTOS KERNEL CODE SECTION
;==============================================================================
            ORG     $00000400       ; Place RTOS kernel safely above vector table

;------------------------------------------------------------------------------
; SYSTEM RESET ROUTINE (res)
; Initialises all kernel data structures, clears TCBs and mutexes, creates
; default User Task 0 (usrcode) and the fallback Idle Task, then dispatches T0.
;------------------------------------------------------------------------------
res:
            OR      #$0700,SR       ; Mask all interrupts during boot
            MOVE.L  #sysstk,SP      ; Initialise supervisor stack pointer

            ; 1. Clear system global variables
            MOVE.L  #0,rdytcb       ; Ready queue head = null
            MOVE.L  #0,rdytail      ; Ready queue tail = null
            MOVE.L  #0,wttcb        ; Wait queue head = null
            MOVE.L  #0,time         ; System tick counter = 0
            MOVE.L  #0,id           ; Current service ID = 0
            MOVE.L  #0,is_idle      ; Not running idle task

            ; 2. Mark all user TCB slots as unused and clear control fields
            MOVE.L  #tcblst,A0      ; A0 -> start of TCB pool
            MOVE.L  #ntcblst,D0     ; D0 = loop counter
res_tcb_lp:
            MOVE.L  #0,tcbused(A0)
            MOVE.L  #0,tcbnext(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)
            ADD.L   #tcblen,A0
            SUB.L   #1,D0
            BNE     res_tcb_lp

            ; 3. Initialise all system mutexes to unlocked (1)
            MOVE.L  #mtxlst,A0
            MOVE.L  #nmutex,D0
res_mtx_lp:
            MOVE.L  #1,mtxval(A0)
            ADD.L   #mtxlen,A0
            SUB.L   #1,D0
            BNE     res_mtx_lp

            ; 4. Set up internal Idle Task TCB (runs when all user tasks block)
            MOVE.L  #idletcb,A0
            BSR     clr_tcb_regs
            MOVE.L  #idle_task,tcbpc(A0)
            MOVE.L  #idlestk,tcba7(A0)
            MOVE.L  #$2000,tcbsr(A0)     ; Supervisor mode, interrupts enabled
            MOVE.L  #1,tcbused(A0)
            MOVE.L  A0,tcbnext(A0)

            ; 5. Create default User Task 0 (T0) in first TCB slot
            MOVE.L  #tcblst,A0
            BSR     clr_tcb_regs
            MOVE.L  #usrcode,tcbpc(A0)   ; T0 starts at usrcode ($1000)
            MOVE.L  #usrstk,tcba7(A0)    ; T0 stack starts at usrstk ($8000)
            MOVE.L  #$2000,tcbsr(A0)     ; SR: Supervisor mode, INT mask = 000
            MOVE.L  #1,tcbused(A0)
            MOVE.L  A0,tcbnext(A0)       ; Circular single-node ready list
            MOVE.L  A0,rdytcb            ; Head = T0
            MOVE.L  A0,rdytail           ; Tail = T0

            ; 6. Dispatch Task 0 immediately
            BRA     disp

;------------------------------------------------------------------------------
; FIRST-LEVEL INTERRUPT HANDLER (FLIH)
; Unified entry for hardware timer interrupts (fltint) and TRAP #0 system
; calls (flsint). Preserves D0 and A0 completely untouched before saving the
; full register context into the active TCB.
;------------------------------------------------------------------------------
fltint:                             ; ENTRY FROM LEVEL 1 TIMER INTERRUPT
            OR      #$0700,SR       ; Mask all interrupts (atomic kernel)
            MOVE.L  D0,d0sav        ; Preserve user D0
            MOVE.L  #systim,id      ; Record service ID = 0 (Timer)
            BRA     fl1

flsint:                             ; ENTRY FROM TRAP #0 (SOFTWARE INTERRUPT)
            OR      #$0700,SR       ; Mask all interrupts immediately
            MOVE.L  D0,d0sav        ; Preserve user D0
            MOVE.L  D0,id           ; Record service ID = requested function
            BRA     fl1

fl1:
            MOVE.L  A0,a0sav        ; Preserve user A0 before using A0 as pointer

            ; Select active TCB (User TCB vs. Internal Idle TCB)
            MOVE.L  is_idle,D0
            BEQ     fl_user_tcb
            MOVE.L  #idletcb,A0
            BRA     fl_save_ctx

fl_user_tcb:
            MOVE.L  rdytcb,A0       ; A0 -> currently running user TCB

fl_save_ctx:
            ; Store original D0 (from d0sav) and D1-D7 into TCB
            MOVE.L  d0sav,D0
            MOVE.L  D0,tcbd0(A0)
            MOVE.L  D1,tcbd1(A0)
            MOVE.L  D2,tcbd2(A0)
            MOVE.L  D3,tcbd3(A0)
            MOVE.L  D4,tcbd4(A0)
            MOVE.L  D5,tcbd5(A0)
            MOVE.L  D6,tcbd6(A0)
            MOVE.L  D7,tcbd7(A0)

            ; Store original A0 (from a0sav) and A1-A6 into TCB
            MOVE.L  a0sav,D0
            MOVE.L  D0,tcba0(A0)
            MOVE.L  A1,tcba1(A0)
            MOVE.L  A2,tcba2(A0)
            MOVE.L  A3,tcba3(A0)
            MOVE.L  A4,tcba4(A0)
            MOVE.L  A5,tcba5(A0)
            MOVE.L  A6,tcba6(A0)

            ; Pop 2-byte Status Register (SR) from exception frame
            MOVE.L  #0,D0
            MOVE.W  (SP),D0
            ADD.L   #2,SP
            MOVE.L  D0,tcbsr(A0)

            ; Pop 4-byte Program Counter (PC) from exception frame
            MOVE.L  (SP),D0
            ADD.L   #4,SP
            MOVE.L  D0,tcbpc(A0)

            ; Save restored task Stack Pointer (A7)
            MOVE.L  A7,tcba7(A0)

            ; Switch to dedicated kernel stack
            MOVE.L  #sysstk,SP

;==============================================================================
; SECOND-LEVEL SERVICE ROUTINES (SWITCH TABLE ON 'id')
;==============================================================================
serv:
            MOVE.L  id,D0
            CMP.L   #systim,D0      ; ID 0: Hardware Timer Tick
            BEQ     srv_timer
            CMP.L   #syscr,D0       ; ID 1: Create Task
            BEQ     srv_create
            CMP.L   #sysdel,D0      ; ID 2: Delete Task
            BEQ     srv_delete
            CMP.L   #syswtmx,D0     ; ID 3: Wait on Mutex
            BEQ     srv_wt_mtx
            CMP.L   #syssgmx,D0     ; ID 4: Signal Mutex
            BEQ     srv_sg_mtx
            CMP.L   #sysinmx,D0     ; ID 5: Initialise Mutex
            BEQ     srv_in_mtx
            CMP.L   #syswttm,D0     ; ID 6: Wait on Timer
            BEQ     srv_wt_tim

            ; Unknown System Call ID -> return error code in caller's D0
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched
            MOVE.L  #err_fail,tcbd0(A0)
            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 0: HARDWARE TIMER INTERRUPT (srv_timer)
; Increments global tick counter, wakes any tasks whose timer interval has
; elapsed, and rotates the ready queue in O(1) time for round-robin slicing.
;------------------------------------------------------------------------------
srv_timer:
            MOVE.L  time,D0         ; Increment monotonic system clock
            ADD.L   #1,D0
            MOVE.L  D0,time         ; D0 = current system tick

            ; Scan linear wait list (wttcb) for expired timer tasks
            MOVE.L  #0,A1           ; A1 = predecessor in wait list
            MOVE.L  wttcb,A0        ; A0 = current node in wait list

tm_scan_lp:
            CMP.L   #0,A0
            BEQ     tm_scan_done

            MOVE.L  tcbnext(A0),A2  ; Save next pointer before unlinking

            MOVE.L  tcbwtype(A0),D1
            CMP.L   #wt_timer,D1
            BNE     tm_next_node    ; Skip tasks blocked on mutexes

            ; Check if (time - tcbwtim) >= 0
            MOVE.L  time,D1
            SUB.L   tcbwtim(A0),D1
            BMI     tm_next_node    ; Not yet expired

            ; Expired: unlink A0 from wait list
            CMP.L   #0,A1
            BNE     tm_unlink_mid
            MOVE.L  A2,wttcb        ; Removed head of wait list
            BRA     tm_requeue

tm_unlink_mid:
            MOVE.L  A2,tcbnext(A1)  ; Bypass A0

tm_requeue:
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            BSR     enq_ready       ; O(1) append to ready list
            MOVE.L  A2,A0           ; Advance current node (A1 unchanged)
            BRA     tm_scan_lp

tm_next_node:
            MOVE.L  A0,A1           ; Advance predecessor
            MOVE.L  A2,A0           ; Advance current
            BRA     tm_scan_lp

tm_scan_done:
            ; O(1) Round-Robin rotation: advance both rdytcb and rdytail
            MOVE.L  is_idle,D0
            BNE     sched           ; If CPU was idle, run new head directly
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched
            MOVE.L  A0,rdytail          ; Old head becomes new tail
            MOVE.L  tcbnext(A0),rdytcb  ; Next node becomes new head
            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 1: CREATE TASK (syscr)
; Parameters: D1 = Start PC of new task, D2 = Top-of-Stack (SP) of new task.
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if TCB pool is full.
;------------------------------------------------------------------------------
srv_create:
            MOVE.L  rdytcb,A3       ; A3 -> calling task's TCB

            ; Search TCB pool for an unused slot
            MOVE.L  #tcblst,A0
            MOVE.L  #ntcblst,D0
cr_find_lp:
            MOVE.L  tcbused(A0),D3
            BEQ     cr_found
            ADD.L   #tcblen,A0
            SUB.L   #1,D0
            BNE     cr_find_lp

            ; No free TCBs available
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

cr_found:
            BSR     clr_tcb_regs
            MOVE.L  tcbd1(A3),tcbpc(A0) ; Start PC = D1
            MOVE.L  tcbd2(A3),tcba7(A0) ; Top-of-Stack = D2
            MOVE.L  #$2000,tcbsr(A0)    ; Supervisor mode, interrupts enabled
            MOVE.L  #1,tcbused(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)

            BSR     enq_ready           ; O(1) append to ready queue
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 2: DELETE TASK (sysdel)
; Terminates the calling task, frees its TCB slot, and schedules the next task.
;------------------------------------------------------------------------------
srv_delete:
            MOVE.L  rdytcb,A0
            CMP.L   #0,A0
            BEQ     sched

            BSR     deq_ready_head      ; O(1) remove head from ready queue

            MOVE.L  #0,tcbused(A0)      ; Return TCB slot to free pool
            MOVE.L  #0,tcbnext(A0)
            MOVE.L  #wt_none,tcbwtype(A0)
            MOVE.L  #0,tcbwtim(A0)
            MOVE.L  #0,tcbmid(A0)

            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 3: WAIT ON MUTEX (syswtmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1).
; Returns   : D0 = 0 (err_ok) when acquired, -1 (err_fail) if bad ID.
;------------------------------------------------------------------------------
srv_wt_mtx:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1

            BMI     wtmx_bad_id
            CMP.L   #nmutex,D1
            BPL     wtmx_bad_id

            MOVE.L  #mtxlst,A1
            MOVE.L  D1,D2
            LSL.L   #2,D2
            ADD.L   D2,A1           ; A1 -> target mutex

            MOVE.L  mtxval(A1),D2
            BEQ     wtmx_block      ; Locked (0) -> block caller

            ; Unlocked (1) -> acquire lock (0) and continue
            MOVE.L  #0,mtxval(A1)
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

wtmx_block:
            MOVE.L  #err_ok,tcbd0(A3)
            BSR     deq_ready_head          ; O(1) remove caller from ready list
            MOVE.L  #wt_mutex,tcbwtype(A3)
            MOVE.L  D1,tcbmid(A3)
            MOVE.L  A3,A0
            BSR     enq_wait                ; Append caller to wait list
            BRA     sched

wtmx_bad_id:
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 4: SIGNAL MUTEX (syssgmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1).
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if bad ID.
;------------------------------------------------------------------------------
srv_sg_mtx:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1

            BMI     sgmx_bad_id
            CMP.L   #nmutex,D1
            BPL     sgmx_bad_id

            MOVE.L  #mtxlst,A2
            MOVE.L  D1,D2
            LSL.L   #2,D2
            ADD.L   D2,A2           ; A2 -> target mutex

            ; Find first task in wait list waiting on Mutex D1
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
            BSR     enq_ready       ; O(1) place woken task on ready list
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

sgmx_none_wt:
            MOVE.L  #1,mtxval(A2)   ; No waiters -> set mutex = 1
            MOVE.L  #err_ok,tcbd0(A3)
            BRA     sched

sgmx_bad_id:
            MOVE.L  #err_fail,tcbd0(A3)
            BRA     sched

;------------------------------------------------------------------------------
; SERVICE 5: INITIALISE MUTEX (sysinmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1), D2 = Initial value (0 or 1).
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if bad ID or value.
;------------------------------------------------------------------------------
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

;------------------------------------------------------------------------------
; SERVICE 6: WAIT ON TIMER (syswttm)
; Parameters: D1 = Number of timer ticks to wait (0 = immediate yield).
; Returns   : D0 = 0 (err_ok).
;------------------------------------------------------------------------------
srv_wt_tim:
            MOVE.L  rdytcb,A3
            MOVE.L  tcbd1(A3),D1
            MOVE.L  #err_ok,tcbd0(A3)

            ; If D1 == 0, yield CPU to next ready task in O(1) time
            CMP.L   #0,D1
            BEQ     wttm_yield

            ; Calculate expiry timestamp
            MOVE.L  time,D2
            ADD.L   D1,D2
            MOVE.L  D2,tcbwtim(A3)
            MOVE.L  #wt_timer,tcbwtype(A3)

            BSR     deq_ready_head  ; O(1) remove caller from ready list
            MOVE.L  A3,A0
            BSR     enq_wait        ; Append to wait list
            BRA     sched

wttm_yield:
            MOVE.L  A3,rdytail
            MOVE.L  tcbnext(A3),rdytcb
            BRA     sched

;==============================================================================
; O(1) KERNEL QUEUE MANAGEMENT SUBROUTINES
;==============================================================================

;------------------------------------------------------------------------------
; enq_ready: O(1) constant-time append of TCB (A0) to tail of circular ready
;            list using rdytcb (head) and rdytail (tail).
;------------------------------------------------------------------------------
enq_ready:
            MOVE.L  rdytcb,D0
            BNE     enqr_nonempty

            ; Empty list -> A0 is both head and tail pointing to itself
            MOVE.L  A0,rdytcb
            MOVE.L  A0,rdytail
            MOVE.L  A0,tcbnext(A0)
            RTS

enqr_nonempty:
            MOVE.L  rdytail,A4      ; A4 -> current tail
            MOVE.L  D0,tcbnext(A0)  ; New tail->next = head
            MOVE.L  A0,tcbnext(A4)  ; Old tail->next = new tail
            MOVE.L  A0,rdytail      ; Update rdytail = new tail
            RTS

;------------------------------------------------------------------------------
; deq_ready_head: O(1) constant-time removal of head node (rdytcb) from the
;                 circular ready list.
;------------------------------------------------------------------------------
deq_ready_head:
            MOVE.L  rdytcb,A4       ; A4 = current head
            CMP.L   #0,A4
            BEQ     deqr_done

            MOVE.L  tcbnext(A4),A5  ; A5 = second node
            CMP.L   A4,A5           ; Only one task in ready list?
            BNE     deqr_multi

            ; List becomes empty
            MOVE.L  #0,rdytcb
            MOVE.L  #0,rdytail
            MOVE.L  #0,tcbnext(A4)
            RTS

deqr_multi:
            MOVE.L  rdytail,A6      ; A6 -> tail node
            MOVE.L  A5,tcbnext(A6)  ; Tail->next = new head (A5)
            MOVE.L  A5,rdytcb       ; Advance head to A5
            MOVE.L  #0,tcbnext(A4)  ; Detach removed TCB
deqr_done:
            RTS

;------------------------------------------------------------------------------
; enq_wait: Appends TCB (A0) to the end of the linear wait list (wttcb).
;------------------------------------------------------------------------------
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

;------------------------------------------------------------------------------
; clr_tcb_regs: Zeroes saved registers D0-D7 and A0-A6 in TCB (A0).
;------------------------------------------------------------------------------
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

;==============================================================================
; SCHEDULER & DISPATCHER (sched / disp)
;==============================================================================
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

            SUB.L   #4,SP           ; Push 32-bit PC
            MOVE.L  tcbpc(A0),D0
            MOVE.L  D0,(SP)

            SUB.L   #2,SP           ; Push 16-bit SR
            MOVE.L  tcbsr(A0),D0
            MOVE.W  D0,(SP)

            MOVE.L  tcbd0(A0),D0    ; Restore final D0 & A0
            MOVE.L  tcba0(A0),A0

            RTE

idle_task:
            BRA     idle_task

;==============================================================================
; RTOS KERNEL VARIABLES & STORAGE
;==============================================================================
            DS.L    0               ; Strictly align kernel RAM to even longword
tcblst      DS.B    tcblen*ntcblst  ; Pool of user Task Control Blocks
idletcb     DS.B    tcblen          ; Dedicated TCB for internal Idle Task
mtxlst      DS.B    mtxlen*nmutex   ; Array of system Mutex Control Blocks
rdytcb      DS.L    1               ; Pointer to head of circular Ready List
rdytail     DS.L    1               ; Pointer to tail of circular Ready List
wttcb       DS.L    1               ; Pointer to head of linear Wait List
a0sav       DS.L    1               ; Temporary save slot for A0 during FLIH
d0sav       DS.L    1               ; Temporary save slot for D0 during FLIH
id          DS.L    1               ; Active interrupt / system call ID
time        DS.L    1               ; Monotonic system timer tick counter
is_idle     DS.L    1               ; Flag: 1 if Idle Task is active, else 0

;==============================================================================
; USER APPLICATION TEST PROGRAMMES (prog1, prog2, prog3)
; Instructions: Uncomment ONLY ONE 'BRA progX' line at 'start_usr' below.
;               Set Hardware Timer Interrupt 1 to 100ms in EASy68K.
;==============================================================================
            ORG     usrcode

start_usr:
;            BRA     prog1           ; Test 1: Stopwatch (Create Task & Wait Time)
;           BRA     prog2           ; Test 2: Radiation Monitor (Mutex Exclusion)
           BRA     prog3           ; Test 3: Dynamic Task Creation & Deletion

;------------------------------------------------------------------------------
; SHARED HELPER: disp_2dec
; Converts binary integer in D0 (0..99) to decimal tens & units and displays
; them on sevseg6 (tens) and sevseg7 (units), with leading-zero blanking.
;------------------------------------------------------------------------------
disp_2dec:
            MOVE.L  D1,-(SP)
            MOVE.L  D2,-(SP)
            MOVE.L  A0,-(SP)

            MOVE.L  #0,D1           ; D1 = tens digit
d2d_tens_lp:
            CMP.L   #10,D0
            BMI     d2d_tens_done
            SUB.L   #10,D0
            ADD.L   #1,D1
            BRA     d2d_tens_lp

d2d_tens_done:
            ; D0 now holds units (0..9), D1 holds tens (0..9)
            MOVE.L  #kseg,A0
            ADD.L   D0,A0
            MOVE.B  (A0),sevseg7    ; Display units digit on rightmost 7-seg

            CMP.L   #0,D1           ; Is tens digit 0?
            BEQ     d2d_blank       ; Yes -> blank leading zero
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg6    ; Display tens digit
            BRA     d2d_exit

d2d_blank:
            MOVE.B  #$00,sevseg6    ; Blank unused leading digit

d2d_exit:
            MOVE.L  (SP)+,A0
            MOVE.L  (SP)+,D2
            MOVE.L  (SP)+,D1
            RTS

; 7-Segment Display Lookup Table (0-F)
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
            DS.L    0               ; Force even longword alignment

;******************************************************************************
; TEST PROGRAMME 1 (prog1): STOPWATCH (Testing Create Task & Wait Time)
; - Hardware Timer 1 set to 100ms.
; - Pinned Variables: p1_running ($00002000), p1_secs ($00002004).
; - Pushbutton 0 (bit 0, rightmost): Start / Stop toggle (falling-edge).
; - Pushbutton 1 (bit 1, second from right): Stop & Reset stopwatch to 0.
;******************************************************************************
prog1:
            ; Blank leftmost 6 digits
            MOVE.B  #$00,sevseg0
            MOVE.B  #$00,sevseg1
            MOVE.B  #$00,sevseg2
            MOVE.B  #$00,sevseg3
            MOVE.B  #$00,sevseg4
            MOVE.B  #$00,sevseg5

            MOVE.L  #0,p1_running   ; Start in stopped state (0)
            MOVE.L  #0,p1_secs      ; Initial time = 0s
            MOVE.L  #0,D0
            BSR     disp_2dec       ; Immediately show ' 0'

            ; Spawn Task 1 (Edge-triggered switch scanner) with stack at $7000
            MOVE.L  #syscr,D0
            MOVE.L  #p1_t1,D1
            MOVE.L  #$00007000,D2
            TRAP    #sys

p1_t0_loop:
            MOVE.L  p1_secs,D0
            BSR     disp_2dec       ; Refresh 2-digit display

            MOVE.L  p1_running,D0
            BNE     p1_t0_run

            ; Paused: yield CPU immediately (D1=0) so T1 samples switches continuously
            MOVE.L  #syswttm,D0
            MOVE.L  #0,D1
            TRAP    #sys
            BRA     p1_t0_loop

p1_t0_run:
            ; Running: wait 10 timer intervals (10 * 100ms = 1.0s)
            MOVE.L  #syswttm,D0
            MOVE.L  #10,D1
            TRAP    #sys

            ; Verify still running after 1s sleep before incrementing
            MOVE.L  p1_running,D0
            BEQ     p1_t0_loop

            MOVE.L  p1_secs,D0
            ADD.L   #1,D0
            CMP.L   #100,D0
            BMI     p1_t0_save
            MOVE.L  #0,D0           ; Wrap 99 -> 0
p1_t0_save:
            MOVE.L  D0,p1_secs
            BRA     p1_t0_loop

; --- Task 1 (prog1): Non-Blocking Edge-Triggered Switch Scanner ---
p1_t1:
            MOVE.L  #$000000FF,D4   ; D4 = previous switch state (all released = 1)

p1_t1_poll:
            MOVE.B  sw,D0           ; Read current active-LOW switches
            AND.L   #$000000FF,D0

            ; Detect newly pressed buttons: edge = prev_sw AND (NOT curr_sw)
            MOVE.L  D0,D1
            NOT.L   D1
            AND.L   D4,D1           ; Bit is 1 ONLY on 1->0 falling edge
            MOVE.L  D0,D4           ; Save current switch byte as previous

            ; Check Bit 0 (Pushbutton 0: Start/Stop toggle)
            MOVE.L  D1,D2
            AND.L   #$01,D2
            BEQ     p1_chk_btn1
            MOVE.L  p1_running,D2
            EOR.L   #$01,D2
            MOVE.L  D2,p1_running

p1_chk_btn1:
            ; Check Bit 1 (Pushbutton 1: Stop & Reset)
            MOVE.L  D1,D2
            AND.L   #$02,D2
            BEQ     p1_t1_poll
            MOVE.L  #0,p1_running
            MOVE.L  #0,p1_secs
            MOVE.L  #0,D0
            BSR     disp_2dec
            BRA     p1_t1_poll

;******************************************************************************
; TEST PROGRAMME 2 (prog2): RADIATION MONITOR (Testing Mutex Synchronisation)
; - Hardware Timer 1 set to 100ms.
; - Mutex 0 protects shared counter 'p2_c'.
; - Pinned Variables: p2_a ($00002010), p2_b ($00002014), p2_c ($00002018).
; - Left 4 7-segment digits (sevseg0..sevseg3): Cleared / blanked ($00).
; - Right 4 7-segment digits (sevseg4..sevseg7): Display critical threshold (hex).
; - RH LED (bit 0, $01): Lights if p2_c exceeds p2_crit.
; - LH LED (bit 7, $80): Lights if (p2_a + p2_b - p2_c) > 2 (mutex failure).
;******************************************************************************
p2_crit     EQU     $00002000       ; Critical radiation threshold (16-bit hex)

prog2:
            ; Clear all 7-segment digits and LEDs at startup
            MOVE.B  #$00,sevseg0
            MOVE.B  #$00,sevseg1
            MOVE.B  #$00,sevseg2
            MOVE.B  #$00,sevseg3
            MOVE.B  #$00,sevseg4
            MOVE.B  #$00,sevseg5
            MOVE.B  #$00,sevseg6
            MOVE.B  #$00,sevseg7
            MOVE.B  #$00,led

            ; Display critical threshold on RIGHT half of 7-segment display (4..7)
            MOVE.L  #p2_crit,D0
            BSR     p2_disp_right4

            ; Reset pinned counters
            MOVE.L  #0,p2_a
            MOVE.L  #0,p2_b
            MOVE.L  #0,p2_c

            ; Initialise Mutex 0 to 1 (unlocked)
            MOVE.L  #sysinmx,D0
            MOVE.L  #0,D1
            MOVE.L  #1,D2
            TRAP    #sys

            ; Create Task 1 (Detector B) with stack at $7000
            MOVE.L  #syscr,D0
            MOVE.L  #p2_t1,D1
            MOVE.L  #$00007000,D2
            TRAP    #sys

            ; Create Task 2 (8-second integrity checker) with stack at $6000
            MOVE.L  #syscr,D0
            MOVE.L  #p2_t2,D1
            MOVE.L  #$00006000,D2
            TRAP    #sys

; --- Task 0 (prog2): Detector A ---
p2_t0_loop:
            MOVE.L  p2_a,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_a

; --- FAULT INJECTION TOGGLE (Task 0) ---
; To inject a race condition and trigger LH LED ($80), comment out the
; 3 'Wait Mutex' lines below AND the 3 'Signal Mutex' lines below.
            MOVE.L  #syswtmx,D0     ; [FAULT INJECT: Comment out to disable lock]
            MOVE.L  #0,D1           ; [FAULT INJECT: Comment out to disable lock]
            TRAP    #sys            ; [FAULT INJECT: Comment out to disable lock]

            ; Critical section: read-modify-write shared total p2_c
            MOVE.L  p2_c,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_c

            MOVE.L  #syssgmx,D0     ; [FAULT INJECT: Comment out to disable unlock]
            MOVE.L  #0,D1           ; [FAULT INJECT: Comment out to disable unlock]
            TRAP    #sys            ; [FAULT INJECT: Comment out to disable unlock]
; --- END FAULT INJECTION TOGGLE ---

            MOVE.L  p2_c,D0
            CMP.L   #p2_crit,D0
            BLS     p2_t0_yield
            OR.B    #$01,led        ; Light RH LED (bit 0) on threshold exceeded

p2_t0_yield:
            MOVE.L  #syswttm,D0     ; Yield CPU so Detector B gets equal turns
            MOVE.L  #0,D1
            TRAP    #sys
            BRA     p2_t0_loop

; --- Task 1 (prog2): Detector B ---
p2_t1:
            MOVE.L  p2_b,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_b

; --- FAULT INJECTION TOGGLE (Task 1) ---
; To inject a race condition and trigger LH LED ($80), comment out the
; 3 'Wait Mutex' lines below AND the 3 'Signal Mutex' lines below.
            MOVE.L  #syswtmx,D0     ; [FAULT INJECT: Comment out to disable lock]
            MOVE.L  #0,D1           ; [FAULT INJECT: Comment out to disable lock]
            TRAP    #sys            ; [FAULT INJECT: Comment out to disable lock]

            ; Critical section: read-modify-write shared total p2_c
            MOVE.L  p2_c,D0
            ADD.L   #1,D0
            MOVE.L  D0,p2_c

            MOVE.L  #syssgmx,D0     ; [FAULT INJECT: Comment out to disable unlock]
            MOVE.L  #0,D1           ; [FAULT INJECT: Comment out to disable unlock]
            TRAP    #sys            ; [FAULT INJECT: Comment out to disable unlock]
; --- END FAULT INJECTION TOGGLE ---

            MOVE.L  p2_c,D0
            CMP.L   #p2_crit,D0
            BLS     p2_t1_yield
            OR.B    #$01,led        ; Light RH LED (bit 0) on threshold exceeded

p2_t1_yield:
            MOVE.L  #syswttm,D0     ; Yield CPU so Detector A gets equal turns
            MOVE.L  #0,D1
            TRAP    #sys
            BRA     p2_t1

; --- Task 2 (prog2): 8-Second Mutex Integrity Checker ---
p2_t2:
            MOVE.L  #syswttm,D0     ; Wait 80 ticks (8.0 seconds at 100ms/tick)
            MOVE.L  #80,D1
            TRAP    #sys

            MOVE.L  #syswtmx,D0     ; Lock Mutex 0 for consistent snapshot
            MOVE.L  #0,D1
            TRAP    #sys

            ; Check mutex integrity: if (a + b - c) > 2, light LH LED (bit 7)
            MOVE.L  p2_a,D1
            ADD.L   p2_b,D1
            SUB.L   p2_c,D1
            CMP.L   #2,D1
            BLE     p2_t2_ok
            OR.B    #$80,led        ; Fault detected: race condition occurred!

p2_t2_ok:
            MOVE.L  #syssgmx,D0     ; Release Mutex 0
            MOVE.L  #0,D1
            TRAP    #sys

            MOVE.L  #sysdel,D0      ; Terminate Task 2
            TRAP    #sys

; Helper: Displays lower 16 bits of D0 in hex across RIGHT half (sevseg4..sevseg7)
p2_disp_right4:
            MOVE.L  D0,D1
            AND.L   #$0F,D1
            MOVE.L  #kseg,A0
            ADD.L   D1,A0
            MOVE.B  (A0),sevseg7    ; Least significant hex digit of right half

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
            MOVE.B  (A0),sevseg4    ; Most significant hex digit of right half
            RTS

;******************************************************************************
; TEST PROGRAMME 3 (prog3): TASK DELETION & TCB RECYCLING DEMONSTRATION
; - Pinned Variables: p3_done ($00002020), p3_tcb_cnt ($00002024).
; - sevseg0 (leftmost digit): Phase indicator ('1'=Worker, '2'=Fill, 'E'=Pass).
; - sevseg1 (second from left): Live count of active tasks created (1..8).
; - sevseg7 (rightmost digit): Worker task counter (1..5), blanks on exit.
; - LED 7 (bit 7, $80): Continuous heartbeat task indicator.
; - LED 0 (bit 0, $01): Lights when TCB recycling & overflow check pass.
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
            MOVE.L  #1,p3_tcb_cnt   ; Task 0 is active (1 TCB in use)
            MOVE.B  #$06,sevseg0    ; Phase '1' on leftmost digit (sevseg0)
            BSR     p3_disp_cnt     ; Show '1' active task on sevseg1 ('11')

            ; Pause 2.5s (25 ticks) so initial state ('11') is clearly visible
            MOVE.L  #syswttm,D0
            MOVE.L  #25,D1
            TRAP    #sys

            ; 1. Spawn persistent Heartbeat Task (flashes LED 7)
            MOVE.L  #syscr,D0
            MOVE.L  #p3_heartbeat,D1
            MOVE.L  #$00007000,D2
            TRAP    #sys
            ADD.L   #1,p3_tcb_cnt   ; 2 TCBs in use
            BSR     p3_disp_cnt     ; Show '2' on sevseg1 ('12')

            ; Pause 2.5s (25 ticks) to observe 2 active tasks ('12')
            MOVE.L  #syswttm,D0
            MOVE.L  #25,D1
            TRAP    #sys

            ; 2. Spawn finite Worker Task (counts 1..5 on sevseg7 then calls sysdel)
            MOVE.L  #syscr,D0
            MOVE.L  #p3_worker,D1
            MOVE.L  #$00006800,D2
            TRAP    #sys
            ADD.L   #1,p3_tcb_cnt   ; 3 TCBs in use
            BSR     p3_disp_cnt     ; Show '3' on sevseg1 ('13')

            ; 3. Wait until Worker Task signals completion
p3_wait_wrk:
            MOVE.L  #syswttm,D0
            MOVE.L  #5,D1
            TRAP    #sys
            MOVE.L  p3_done,D0
            BEQ     p3_wait_wrk

            ; Allow 10 ticks (1.0s) so Worker finishes executing sysdel
            MOVE.L  #syswttm,D0
            MOVE.L  #10,D1
            TRAP    #sys
            SUB.L   #1,p3_tcb_cnt   ; Worker deleted -> drops from 3 back to 2!
            MOVE.B  #$5B,sevseg0    ; Phase '2' (Recycling/Fill) on sevseg0
            BSR     p3_disp_cnt     ; Show '2' on sevseg1 ('22' proves deletion!)

            ; Pause 3.0s (30 ticks) so the drop back to '22' is clearly visible
            MOVE.L  #syswttm,D0
            MOVE.L  #30,D1
            TRAP    #sys

            ; 4. Slowly spawn 6 dummy tasks (reusing Worker's TCB slot -> 3..8)
            MOVE.L  #6,D4
            MOVE.L  #$00006000,D5
p3_fill_lp:
            MOVE.L  #syscr,D0
            MOVE.L  #p3_dummy,D1
            MOVE.L  D5,D2
            TRAP    #sys
            CMP.L   #err_ok,D0
            BNE     p3_err_ind
            ADD.L   #1,p3_tcb_cnt   ; Climbs 3 -> 4 -> 5 -> 6 -> 7 -> 8
            BSR     p3_disp_cnt     ; Update sevseg1 live ('23'..'28')

            ; Wait 2.0s (20 ticks) per creation so user sees each increment
            MOVE.L  #syswttm,D0
            MOVE.L  #20,D1
            TRAP    #sys

            SUB.L   #$00000200,D5
            SUB.L   #1,D4
            BNE     p3_fill_lp

            ; Pause 2.5s (25 ticks) at '28' (8/8 full) before overflow check
            MOVE.L  #syswttm,D0
            MOVE.L  #25,D1
            TRAP    #sys

            ; 5. Attempt a 9th task creation when all 8 TCBs are full -> must fail!
            MOVE.L  #syscr,D0
            MOVE.L  #p3_dummy,D1
            MOVE.L  #$00005000,D2
            TRAP    #sys
            CMP.L   #err_fail,D0
            BNE     p3_err_ind

            ; All checks passed: light LED 0 and display 'E8' on LEFT digits (0..1)
            OR.B    #$01,led
            MOVE.B  #$79,sevseg0    ; 'E' (End/Pass) on leftmost digit
            BSR     p3_disp_cnt     ; '8' on second-from-left digit

p3_t0_idle:
            MOVE.L  #syswttm,D0
            MOVE.L  #10,D1
            TRAP    #sys
            BRA     p3_t0_idle

p3_err_ind:
            OR.B    #$40,led        ; Light LED 6 on unexpected failure
            BRA     p3_t0_idle

; Helper: Displays current active task count (p3_tcb_cnt) on LEFT side (sevseg1)
p3_disp_cnt:
            MOVE.L  p3_tcb_cnt,D0
            AND.L   #$0F,D0
            MOVE.L  #kseg,A0
            ADD.L   D0,A0
            MOVE.B  (A0),sevseg1
            RTS

; --- Finite Worker Task: Counts 1..5 on sevseg7 (rightmost), then self-deletes ---
p3_worker:
            MOVE.L  #1,D3
p3_wrk_lp:
            MOVE.L  #kseg,A0
            ADD.L   D3,A0
            MOVE.B  (A0),sevseg7    ; Display 1..5 on rightmost digit

            MOVE.L  #syswttm,D0     ; Wait 20 ticks (2.0s per step)
            MOVE.L  #20,D1
            TRAP    #sys

            ADD.L   #1,D3
            CMP.L   #6,D3
            BNE     p3_wrk_lp

            MOVE.B  #$00,sevseg7    ; Blank rightmost digit upon completion
            MOVE.L  #1,p3_done      ; Notify Task 0
            MOVE.L  #sysdel,D0      ; Self-delete and free TCB
            TRAP    #sys

; --- Persistent Heartbeat Task: Toggles LED 7 every 0.5s ---
p3_heartbeat:
            EOR.B   #$80,led        ; Toggle LED 7
            MOVE.L  #syswttm,D0
            MOVE.L  #5,D1
            TRAP    #sys
            BRA     p3_heartbeat

; --- Dummy Task: Holds a TCB slot cleanly while sleeping ---
p3_dummy:
            MOVE.L  #syswttm,D0
            MOVE.L  #50,D1
            TRAP    #sys
            BRA     p3_dummy

;==============================================================================
; PINNED USER TEST VARIABLES (FIXED READABLE MEMORY LOCATIONS AT $00002000+)
;==============================================================================
            ORG     $00002000       ; Test 1 (Stopwatch) Variables
p1_running  DS.L    1               ; $00002000: 0 = Paused, 1 = Running
p1_secs     DS.L    1               ; $00002004: Elapsed seconds (0..99)

            ORG     $00002010       ; Test 2 (Radiation Monitor) Variables
p2_a        DS.L    1               ; $00002010: Detector A pulse count
p2_b        DS.L    1               ; $00002014: Detector B pulse count
p2_c        DS.L    1               ; $00002018: Shared total count (a + b)

            ORG     $00002020       ; Test 3 (Task Deletion & TCB Reuse) Variables
p3_done     DS.L    1               ; $00002020: Worker completion flag (0/1)
p3_tcb_cnt  DS.L    1               ; $00002024: Active TCB allocation tracker (1..8)

            END     res
*~Font name~Courier New~
*~Font size~10~
*~Tab type~1~
*~Tab size~4~
