*------------------------------------------------------------------------------
* Title      : EEE8087 Real-Time Operating System (RTOS) & Test Suite
* Written by : [Vaishanth Bharadwaj (240405588)]
* Date       : 10/12/2026
* Description: Pre-emptive, time-slicing RTOS for the Motorola 68000 (EASy68K).
*              Supports dynamic task creation/deletion, circular round-robin
*              scheduling, multi-instance mutex synchronisation, and hardware
*              timer delays, accompanied by three integrated test applications.
*------------------------------------------------------------------------------

;==============================================================================
; SYSTEM CONSTANTS & EQUATES
;==============================================================================

; --- System Call Trap & Function Identifiers (passed in D0) ---
sys         equ     0               ; System call trap vector (TRAP #0)
systim      equ     0               ; Internal ID 0: Hardware Timer Interrupt
syscr       equ     1               ; Function 1: Create new task (D1=PC, D2=SP)
sysdel      equ     2               ; Function 2: Delete calling task
syswtmx     equ     3               ; Function 3: Wait on mutex (D1=Mutex ID)
syssgmx     equ     4               ; Function 4: Signal mutex (D1=Mutex ID)
sysinmx     equ     5               ; Function 5: Initialise mutex (D1=ID, D2=Val)
syswttm     equ     6               ; Function 6: Wait on timer (D1=Ticks)

; --- Return Status Codes (returned in D0) ---
err_ok      equ     0               ; System call succeeded
err_fail    equ     -1              ; System call failed (full TCBs / bad param)

; --- Memory Map & System Sizing Constants ---
sysstk      equ     $00000800       ; System/Reset initial stack pointer
usrcode     equ     $00001000       ; Start address of User Task 0 (T0)
usrstk      equ     $00008000       ; Default top-of-stack for User Task 0
idlestk     equ     $00000A00       ; Private stack top for internal Idle Task

ntcblst     equ     8               ; Maximum number of concurrent user TCBs
nmutex      equ     4               ; Number of available system mutexes

; --- Wait Reason Flags (stored in tcbwtype) ---
wt_none     equ     0               ; Task is not waiting (Ready or Unused)
wt_timer    equ     1               ; Task is blocked waiting for timer expiry
wt_mutex    equ     2               ; Task is blocked waiting for a mutex

; --- Hardware Memory-Mapped I/O Addresses (EASy68K Peripherals) ---
sevseg0     equ     $00E00000       ; 7-Segment Display Digit 0 (Leftmost)
sevseg1     equ     $00E00002       ; 7-Segment Display Digit 1
sevseg2     equ     $00E00004       ; 7-Segment Display Digit 2
sevseg3     equ     $00E00006       ; 7-Segment Display Digit 3
sevseg4     equ     $00E00008       ; 7-Segment Display Digit 4
sevseg5     equ     $00E0000A       ; 7-Segment Display Digit 5
sevseg6     equ     $00E0000C       ; 7-Segment Display Digit 6 (Tens)
sevseg7     equ     $00E0000E       ; 7-Segment Display Digit 7 (Rightmost/Units)
led         equ     $00E00010       ; 8-bit LED array (Bit 0 = RH, Bit 7 = LH)
sw_perm     equ     $00E00012       ; 8-bit Toggle/Permanent switches
sw          equ     $00E00014       ; 8-bit Push-button switches (Active-LOW)

;==============================================================================
; DATA STRUCTURE DEFINITIONS (OFFSETS)
;==============================================================================

; --- Task Control Block (TCB) Record Structure ---
tcb         org     0               ; Offsets relative to base of TCB
tcbd0       ds.l    1               ; Saved Data Register D0
tcbd1       ds.l    1               ; Saved Data Register D1
tcbd2       ds.l    1               ; Saved Data Register D2
tcbd3       ds.l    1               ; Saved Data Register D3
tcbd4       ds.l    1               ; Saved Data Register D4
tcbd5       ds.l    1               ; Saved Data Register D5
tcbd6       ds.l    1               ; Saved Data Register D6
tcbd7       ds.l    1               ; Saved Data Register D7
tcba0       ds.l    1               ; Saved Address Register A0
tcba1       ds.l    1               ; Saved Address Register A1
tcba2       ds.l    1               ; Saved Address Register A2
tcba3       ds.l    1               ; Saved Address Register A3
tcba4       ds.l    1               ; Saved Address Register A4
tcba5       ds.l    1               ; Saved Address Register A5
tcba6       ds.l    1               ; Saved Address Register A6
tcba7       ds.l    1               ; Saved Stack Pointer (A7 / SP)
tcbsr       ds.l    1               ; Saved Status Register (16-bit in low word)
tcbpc       ds.l    1               ; Saved Program Counter (32-bit address)
tcbnext     ds.l    1               ; Pointer to next TCB in Ready or Wait list
tcbused     ds.l    1               ; Allocation flag: 0 = Free, 1 = In Use
tcbwtim     ds.l    1               ; Target system tick count for timer wake-up
tcbwtype    ds.l    1               ; Wait state type (wt_none / wt_timer / wt_mutex)
tcbmid      ds.l    1               ; Mutex ID being waited on (if wt_mutex)
tcblen      equ     *               ; Total length of one TCB record in bytes

; --- Mutex Control Block Structure ---
mtx         org     0               ; Offsets relative to base of Mutex record
mtxval      ds.l    1               ; Mutex state: 1 = Unlocked/Available, 0 = Locked
mtxlen      equ     *               ; Total length of one Mutex record in bytes

;==============================================================================
; INTERRUPT VECTOR TABLE (LOW MEMORY)
;==============================================================================
            org     $00000000

            dc.l    sysstk          ; $00: Initial Supervisor Stack Pointer
            dc.l    res             ; $04: Initial Program Counter (Reset Vector)

            org     $00000064
            dc.l    fltint          ; $64: Level 1 Autovector (Hardware Timer)

            org     $00000080
            dc.l    flsint          ; $80: TRAP #0 Vector (RTOS System Calls)

;==============================================================================
; RTOS KERNEL CODE SECTION
;==============================================================================
            org     $00000400       ; Place RTOS kernel safely above vector table

;------------------------------------------------------------------------------
; SYSTEM RESET ROUTINE (res)
; Initialises all kernel data structures, clears TCBs and mutexes, creates
; default User Task 0 (usrcode) and the fallback Idle Task, then dispatches T0.
;------------------------------------------------------------------------------
res:
            or      #$0700,sr       ; Ensure all interrupts are masked during boot
            move.l  #sysstk,sp      ; Initialise supervisor stack pointer

            ; 1. Clear system global variables
            move.l  #0,rdytcb       ; Ready queue initially empty
            move.l  #0,wttcb        ; Wait queue initially empty
            move.l  #0,time         ; System tick counter = 0
            move.l  #0,id           ; Current service ID = 0
            move.l  #0,is_idle      ; Not currently running idle task

            ; 2. Mark all user TCB slots as unused and zero their contents
            move.l  #tcblst,a0      ; A0 -> start of TCB pool
            move.l  #ntcblst,d0     ; D0 = loop counter (number of TCBs)
res_tcb_lp:
            move.l  #0,tcbused(a0)  ; Mark TCB as free
            move.l  #0,tcbnext(a0)  ; Clear next pointer
            move.l  #wt_none,tcbwtype(a0)
            move.l  #0,tcbwtim(a0)
            move.l  #0,tcbmid(a0)
            add.l   #tcblen,a0      ; Advance to next TCB slot
            sub.l   #1,d0
            bne     res_tcb_lp

            ; 3. Initialise all system mutexes to unlocked (1) by default
            move.l  #mtxlst,a0      ; A0 -> start of Mutex table
            move.l  #nmutex,d0      ; D0 = number of mutexes
res_mtx_lp:
            move.l  #1,mtxval(a0)   ; Default mutex value = 1 (available)
            add.l   #mtxlen,a0
            sub.l   #1,d0
            bne     res_mtx_lp

            ; 4. Set up the internal Idle Task TCB (used if all user tasks block)
            move.l  #idletcb,a0     ; A0 -> dedicated Idle TCB
            bsr     clr_tcb_regs    ; Zero all general-purpose registers
            move.l  #idle_task,tcbpc(a0) ; Entry point = idle_task
            move.l  #idlestk,tcba7(a0)   ; Private stack top
            move.l  #$2000,tcbsr(a0)     ; Supervisor mode, interrupt mask = 0
            move.l  #1,tcbused(a0)       ; Mark internal TCB active
            move.l  a0,tcbnext(a0)       ; Points to itself

            ; 5. Create default User Task 0 (T0) in first TCB slot
            move.l  #tcblst,a0      ; Allocate TCB[0] for Task 0
            bsr     clr_tcb_regs    ; Clean initial register state
            move.l  #usrcode,tcbpc(a0)   ; T0 starts at usrcode ($1000)
            move.l  #usrstk,tcba7(a0)    ; T0 stack starts at usrstk ($8000)
            move.l  #$2000,tcbsr(a0)     ; SR: Supervisor bit set, INT mask = 000
            move.l  #1,tcbused(a0)       ; Mark TCB[0] as in use
            move.l  a0,tcbnext(a0)       ; Circular single-node ready list
            move.l  a0,rdytcb            ; T0 is the initial running task

            ; 6. Jump directly to Dispatcher to launch Task 0
            bra     disp

;------------------------------------------------------------------------------
; FIRST-LEVEL INTERRUPT HANDLER (FLIH)
; Unified entry point for hardware timer interrupts (fltint) and TRAP #0
; software system calls (flsint). Saves full CPU context of the interrupted
; task into its TCB so the kernel can safely execute service routines.
;------------------------------------------------------------------------------
fltint:                             ; ENTRY FROM LEVEL 1 TIMER INTERRUPT
            or      #$0700,sr       ; Mask all hardware interrupts (uninterruptible)
            move.l  d0,d0sav        ; Temporarily preserve user D0
            move.l  #systim,d0      ; Set kernel service ID = 0 (Timer)
            move.l  d0,id
            move.l  d0sav,d0        ; Restore user D0 prior to context save
            bra     fl1

flsint:                             ; ENTRY FROM TRAP #0 (SOFTWARE INTERRUPT)
            or      #$0700,sr       ; Mask hardware interrupts immediately
            move.l  d0,id           ; D0 holds requested system call function ID
            bra     fl1

fl1:
            move.l  a0,a0sav        ; Preserve user A0 before using A0 as pointer

            ; Determine which TCB was running (User TCB or Internal Idle TCB)
            move.l  is_idle,d0
            beq     fl_user_tcb     ; If is_idle == 0, save into rdytcb
            move.l  #idletcb,a0     ; Otherwise, save into idletcb
            bra     fl_save_ctx

fl_user_tcb:
            move.l  rdytcb,a0       ; A0 -> currently running user TCB

fl_save_ctx:
            ; Save all data registers D0-D7 into TCB
            move.l  d0,tcbd0(a0)
            move.l  d1,tcbd1(a0)
            move.l  d2,tcbd2(a0)
            move.l  d3,tcbd3(a0)
            move.l  d4,tcbd4(a0)
            move.l  d5,tcbd5(a0)
            move.l  d6,tcbd6(a0)
            move.l  d7,tcbd7(a0)

            ; Save original user A0 (from a0sav) and A1-A6 into TCB
            move.l  a0sav,d0
            move.l  d0,tcba0(a0)
            move.l  a1,tcba1(a0)
            move.l  a2,tcba2(a0)
            move.l  a3,tcba3(a0)
            move.l  a4,tcba4(a0)
            move.l  a5,tcba5(a0)
            move.l  a6,tcba6(a0)

            ; Pop 2-byte Status Register (SR) pushed by 68000 exception hardware
            move.l  #0,d0           ; Clear upper word of D0
            move.w  (sp),d0         ; Read SR from exception stack frame
            add.l   #2,sp           ; Advance SP past SR
            move.l  d0,tcbsr(a0)    ; Store SR in TCB

            ; Pop 4-byte Program Counter (PC) pushed by 68000 exception hardware
            move.l  (sp),d0         ; Read return PC from exception stack frame
            add.l   #4,sp           ; Advance SP past PC
            move.l  d0,tcbpc(a0)    ; Store PC in TCB

            ; Save restored task Stack Pointer (A7) into TCB
            move.l  a7,tcba7(a0)

            ; Switch to dedicated kernel stack while executing service routines
            move.l  #sysstk,sp

;==============================================================================
; SECOND-LEVEL SERVICE ROUTINES (SWITCH / DISPATCH TABLE ON 'id')
;==============================================================================
serv:
            move.l  id,d0           ; Load interrupt / system call ID
            cmp.l   #systim,d0      ; ID 0: Hardware Timer Tick?
            beq     srv_timer
            cmp.l   #syscr,d0       ; ID 1: Create Task?
            beq     srv_create
            cmp.l   #sysdel,d0      ; ID 2: Delete Task?
            beq     srv_delete
            cmp.l   #syswtmx,d0     ; ID 3: Wait on Mutex?
            beq     srv_wt_mtx
            cmp.l   #syssgmx,d0     ; ID 4: Signal Mutex?
            beq     srv_sg_mtx
            cmp.l   #sysinmx,d0     ; ID 5: Initialise Mutex?
            beq     srv_in_mtx
            cmp.l   #syswttm,d0     ; ID 6: Wait on Timer?
            beq     srv_wt_tim

            ; Unknown/Invalid System Call ID -> return error code in caller's D0
            move.l  rdytcb,a0
            beq     sched
            move.l  #err_fail,tcbd0(a0)
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 0: HARDWARE TIMER INTERRUPT (srv_timer)
; Increments global system clock, scans the wait list for any tasks whose
; timer delay has expired, transfers them back to the ready queue, and then
; enters the scheduler to perform round-robin time-slicing.
;------------------------------------------------------------------------------
srv_timer:
            move.l  time,d0         ; Increment monotonic system tick counter
            add.l   #1,d0
            move.l  d0,time         ; D0 now holds current system time

            ; Traverse wait list (wttcb) to wake up expired timer tasks
            move.l  #0,a1           ; A1 = previous TCB in wait list (0 = head)
            move.l  wttcb,a0        ; A0 = current TCB being inspected

tm_scan_lp:
            cmp.l   #0,a0           ; Reached end of wait list?
            beq     tm_scan_done

            move.l  tcbnext(a0),a2  ; Save next pointer before potential unlink

            ; Check if this waiting task is waiting on a timer
            move.l  tcbwtype(a0),d1
            cmp.l   #wt_timer,d1
            bne     tm_next_node    ; Not a timer wait (e.g. waiting on mutex)

            ; Check if current time >= tcbwtim (signed comparison handles wrap)
            move.l  time,d1
            sub.l   tcbwtim(a0),d1  ; D1 = time - target_expiry
            bmi     tm_next_node    ; If negative, timer has not yet expired

            ; Timer expired! Unlink A0 from wait list (using A1 as predecessor)
            cmp.l   #0,a1           ; Was A0 at the head of wttcb?
            bne     tm_unlink_mid
            move.l  a2,wttcb        ; Update head of wait list to A2
            bra     tm_requeue

tm_unlink_mid:
            move.l  a2,tcbnext(a1)  ; Bypass A0: prev->next = next

tm_requeue:
            move.l  #wt_none,tcbwtype(a0)
            move.l  #0,tcbwtim(a0)
            bsr     enq_ready       ; Append woken task to end of ready queue
            ; Note: A1 (previous node) stays unchanged since A0 was removed
            move.l  a2,a0           ; Advance A0 to saved next node
            bra     tm_scan_lp

tm_next_node:
            move.l  a0,a1           ; Advance predecessor A1 = A0
            move.l  a2,a0           ; Advance current A0 = A2
            bra     tm_scan_lp

tm_scan_done:
            ; Perform round-robin rotation if user tasks are ready
            move.l  is_idle,d0
            bne     sched           ; If CPU was idle, pick head of ready list
            move.l  rdytcb,a0
            cmp.l   #0,a0
            beq     sched
            move.l  tcbnext(a0),rdytcb ; Rotate ready pointer to next task
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 1: CREATE TASK (syscr)
; Parameters: D1 = Start PC of new task, D2 = Top-of-Stack (SP) of new task.
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if TCB pool is full.
; Behaviour : Allocates an unused TCB, initialises its registers/PC/SP/SR,
;             and inserts it at the tail of the circular ready queue. The
;             calling task continues executing its current time slice.
;------------------------------------------------------------------------------
srv_create:
            move.l  rdytcb,a3       ; A3 -> calling task's TCB

            ; Search TCB pool for a free slot (tcbused == 0)
            move.l  #tcblst,a0      ; A0 -> start of TCB array
            move.l  #ntcblst,d0     ; D0 = total slots to search
cr_find_lp:
            move.l  tcbused(a0),d3
            beq     cr_found        ; Found free TCB at A0!
            add.l   #tcblen,a0
            sub.l   #1,d0
            bne     cr_find_lp

            ; Error: No free TCB slots available
            move.l  #err_fail,tcbd0(a3)
            bra     sched

cr_found:
            ; Initialise new TCB at A0
            bsr     clr_tcb_regs        ; Zero D0-D7 and A0-A6
            move.l  tcbd1(a3),tcbpc(a0) ; New task PC = caller's D1
            move.l  tcbd2(a3),tcba7(a0) ; New task SP = caller's D2
            move.l  #$2000,tcbsr(a0)    ; Supervisor mode, interrupts enabled
            move.l  #1,tcbused(a0)      ; Mark TCB as allocated
            move.l  #wt_none,tcbwtype(a0)
            move.l  #0,tcbwtim(a0)
            move.l  #0,tcbmid(a0)

            ; Enqueue new task at the tail of the ready queue
            bsr     enq_ready

            ; Return success code (0) in caller's D0
            move.l  #err_ok,tcbd0(a3)
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 2: DELETE TASK (sysdel)
; Parameters: None (terminates the currently executing calling task).
; Behaviour : Unlinks calling task from the ready list, marks its TCB unused
;             so memory/slot can be reused, and dispatches the next ready task.
;------------------------------------------------------------------------------
srv_delete:
            move.l  rdytcb,a0       ; A0 -> calling task to delete
            cmp.l   #0,a0
            beq     sched

            ; Remove A0 from circular ready list (updates rdytcb to next task)
            bsr     deq_ready_head

            ; Clear and release TCB slot
            move.l  #0,tcbused(a0)
            move.l  #0,tcbnext(a0)
            move.l  #wt_none,tcbwtype(a0)
            move.l  #0,tcbwtim(a0)
            move.l  #0,tcbmid(a0)

            bra     sched           ; Schedule next ready task (or idle if none)

;------------------------------------------------------------------------------
; SERVICE 3: WAIT ON MUTEX (syswtmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1).
; Returns   : D0 = 0 (err_ok) when mutex acquired, -1 (err_fail) if bad ID.
; Behaviour : If mutex == 1, sets mutex = 0 and caller stays running.
;             If mutex == 0, removes caller from ready list and places it onto
;             the wait list (wttcb) until another task signals this mutex.
;------------------------------------------------------------------------------
srv_wt_mtx:
            move.l  rdytcb,a3       ; A3 -> calling task's TCB
            move.l  tcbd1(a3),d1    ; D1 = requested Mutex ID

            ; Validate Mutex ID (0 <= D1 < nmutex)
            bmi     wtmx_bad_id
            cmp.l   #nmutex,d1
            bpl     wtmx_bad_id

            ; Compute address of Mutex record: mtxlst + (D1 * mtxlen)
            move.l  #mtxlst,a1
            move.l  d1,d2
            lsl.l   #2,d2           ; Multiply by 4 (mtxlen = 4 bytes)
            add.l   d2,a1           ; A1 -> target mutex

            ; Check mutex state
            move.l  mtxval(a1),d2
            beq     wtmx_block      ; If mutex == 0 (locked), caller must block

            ; Mutex is free (1): lock it (0) and allow caller to continue
            move.l  #0,mtxval(a1)
            move.l  #err_ok,tcbd0(a3)
            bra     sched

wtmx_block:
            ; Mutex is locked: move calling task from ready list to wait list
            move.l  #err_ok,tcbd0(a3)       ; Pre-set return status for wake-up
            move.l  a3,a0
            bsr     deq_ready_head          ; Remove A3 from ready list
            move.l  #wt_mutex,tcbwtype(a3)  ; Set wait reason = mutex
            move.l  d1,tcbmid(a3)           ; Record which Mutex ID is awaited
            move.l  a3,a0
            bsr     enq_wait                ; Append A3 to wait list
            bra     sched

wtmx_bad_id:
            move.l  #err_fail,tcbd0(a3)
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 4: SIGNAL MUTEX (syssgmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1).
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if invalid Mutex ID.
; Behaviour : Searches wait list for the first task waiting on Mutex D1.
;             If found, transfers it to the ready list and keeps mutex = 0.
;             If no task is waiting, sets mutex = 1. Caller remains ready.
;------------------------------------------------------------------------------
srv_sg_mtx:
            move.l  rdytcb,a3       ; A3 -> calling task's TCB
            move.l  tcbd1(a3),d1    ; D1 = Mutex ID to signal

            ; Validate Mutex ID (0 <= D1 < nmutex)
            bmi     sgmx_bad_id
            cmp.l   #nmutex,d1
            bpl     sgmx_bad_id

            ; Compute address of Mutex record
            move.l  #mtxlst,a2
            move.l  d1,d2
            lsl.l   #2,d2
            add.l   d2,a2           ; A2 -> target mutex

            ; Scan wait list (wttcb) in FIFO order for first task awaiting D1
            move.l  #0,a1           ; A1 = previous node in wait list
            move.l  wttcb,a0        ; A0 = current node in wait list

sgmx_scan_lp:
            cmp.l   #0,a0           ; End of wait list reached?
            beq     sgmx_none_wt

            move.l  tcbwtype(a0),d2
            cmp.l   #wt_mutex,d2
            bne     sgmx_next

            move.l  tcbmid(a0),d2
            cmp.l   d1,d2           ; Waiting on this specific Mutex ID?
            beq     sgmx_wake_task

sgmx_next:
            move.l  a0,a1           ; Advance prev = current
            move.l  tcbnext(a0),a0  ; Advance current = next
            bra     sgmx_scan_lp

sgmx_wake_task:
            ; Unlink A0 from wait list
            move.l  tcbnext(a0),d2  ; D2 = node after A0
            cmp.l   #0,a1           ; Was A0 at head of wait list?
            bne     sgmx_unlink_mid
            move.l  d2,wttcb        ; Update head of wait list
            bra     sgmx_to_ready

sgmx_unlink_mid:
            move.l  d2,tcbnext(a1)  ; prev->next = next

sgmx_to_ready:
            ; Clear wait fields and enqueue woken task onto ready list
            move.l  #wt_none,tcbwtype(a0)
            move.l  #0,tcbmid(a0)
            bsr     enq_ready
            ; Mutex remains 0 (ownership transferred directly to woken task)
            move.l  #err_ok,tcbd0(a3)
            bra     sched

sgmx_none_wt:
            ; No tasks waiting on this mutex -> mark mutex available (1)
            move.l  #1,mtxval(a2)
            move.l  #err_ok,tcbd0(a3)
            bra     sched

sgmx_bad_id:
            move.l  #err_fail,tcbd0(a3)
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 5: INITIALISE MUTEX (sysinmx)
; Parameters: D1 = Mutex ID (0 to nmutex-1), D2 = Initial value (0 or 1).
; Returns   : D0 = 0 (err_ok) on success, -1 (err_fail) if bad ID or value.
;------------------------------------------------------------------------------
srv_in_mtx:
            move.l  rdytcb,a3       ; A3 -> calling task's TCB
            move.l  tcbd1(a3),d1    ; D1 = Mutex ID
            move.l  tcbd2(a3),d2    ; D2 = Initial value (must be 0 or 1)

            ; Validate Mutex ID
            bmi     inmx_fail
            cmp.l   #nmutex,d1
            bpl     inmx_fail

            ; Validate initial value (0 or 1)
            cmp.l   #0,d2
            beq     inmx_valid
            cmp.l   #1,d2
            bne     inmx_fail

inmx_valid:
            move.l  #mtxlst,a1
            move.l  d1,d3
            lsl.l   #2,d3
            add.l   d3,a1           ; A1 -> target mutex
            move.l  d2,mtxval(a1)   ; Set mutex value to 0 or 1

            move.l  #err_ok,tcbd0(a3)
            bra     sched

inmx_fail:
            move.l  #err_fail,tcbd0(a3)
            bra     sched

;------------------------------------------------------------------------------
; SERVICE 6: WAIT ON TIMER (syswttm)
; Parameters: D1 = Number of timer ticks to sleep.
; Returns   : D0 = 0 (err_ok).
; Behaviour : Moves calling task from ready list to wait list until
;             (time >= current_time + D1). If D1 == 0, yields immediately.
;------------------------------------------------------------------------------
srv_wt_tim:
            move.l  rdytcb,a3       ; A3 -> calling task's TCB
            move.l  tcbd1(a3),d1    ; D1 = ticks to wait
            move.l  #err_ok,tcbd0(a3)

            ; If D1 == 0, simply yield CPU to next ready task without blocking
            cmp.l   #0,d1
            beq     wttm_yield

            ; Calculate wake-up timestamp: tcbwtim = time + D1
            move.l  time,d2
            add.l   d1,d2
            move.l  d2,tcbwtim(a3)
            move.l  #wt_timer,tcbwtype(a3)

            ; Move calling task from ready list to wait list
            move.l  a3,a0
            bsr     deq_ready_head
            move.l  a3,a0
            bsr     enq_wait
            bra     sched

wttm_yield:
            move.l  tcbnext(a3),rdytcb
            bra     sched

;==============================================================================
; KERNEL QUEUE MANAGEMENT SUBROUTINES
;==============================================================================

;------------------------------------------------------------------------------
; enq_ready: Appends TCB pointed to by A0 to the tail of the circular ready
;            list (just before rdytcb). Preserves A1, A2, A3, D1, D2.
;------------------------------------------------------------------------------
enq_ready:
            move.l  rdytcb,d0
            bne     enqr_nonempty

            ; Ready list was empty: A0 becomes sole circular node
            move.l  a0,rdytcb
            move.l  a0,tcbnext(a0)
            rts

enqr_nonempty:
            move.l  rdytcb,a4       ; A4 = head of circular list
enqr_find_tail:
            cmp.l   tcbnext(a4),d0  ; Does A4->next point back to head?
            beq     enqr_insert
            move.l  tcbnext(a4),a4
            bra     enqr_find_tail

enqr_insert:
            move.l  d0,tcbnext(a0)  ; New tail->next = head
            move.l  a0,tcbnext(a4)  ; Old tail->next = new tail
            rts

;------------------------------------------------------------------------------
; deq_ready_head: Removes the head node (rdytcb) from the circular ready list
;                 and advances rdytcb to the next ready task (or 0 if empty).
;------------------------------------------------------------------------------
deq_ready_head:
            move.l  rdytcb,a4       ; A4 = current head
            cmp.l   #0,a4
            beq     deqr_done

            move.l  tcbnext(a4),a5  ; A5 = second node in list
            cmp.l   a4,a5           ; Only one task in ready list?
            bne     deqr_multi

            ; Single element removed -> ready list is now empty
            move.l  #0,rdytcb
            move.l  #0,tcbnext(a4)
            rts

deqr_multi:
            ; Find tail node pointing to A4 so we can relink it to A5
            move.l  a5,a6
deqr_find_tail:
            cmp.l   tcbnext(a6),a4
            beq     deqr_relink
            move.l  tcbnext(a6),a6
            bra     deqr_find_tail

deqr_relink:
            move.l  a5,tcbnext(a6)  ; Tail now points to new head A5
            move.l  a5,rdytcb       ; Advance rdytcb to A5
            move.l  #0,tcbnext(a4)  ; Detach removed TCB
deqr_done:
            rts

;------------------------------------------------------------------------------
; enq_wait: Appends TCB pointed to by A0 to the end of the linear wait list
;           (wttcb, null-terminated). Preserves A3, D1.
;------------------------------------------------------------------------------
enq_wait:
            move.l  #0,tcbnext(a0)  ; New tail always ends with 0
            move.l  wttcb,a4
            cmp.l   #0,a4           ; Is wait list currently empty?
            bne     enqw_find_tail
            move.l  a0,wttcb
            rts

enqw_find_tail:
            move.l  tcbnext(a4),d0
            beq     enqw_attach
            move.l  d0,a4
            bra     enqw_find_tail

enqw_attach:
            move.l  a0,tcbnext(a4)
            rts

;------------------------------------------------------------------------------
; clr_tcb_regs: Zeroes saved registers D0-D7 and A0-A6 in TCB pointed to by A0.
;------------------------------------------------------------------------------
clr_tcb_regs:
            move.l  #0,tcbd0(a0)
            move.l  #0,tcbd1(a0)
            move.l  #0,tcbd2(a0)
            move.l  #0,tcbd3(a0)
            move.l  #0,tcbd4(a0)
            move.l  #0,tcbd5(a0)
            move.l  #0,tcbd6(a0)
            move.l  #0,tcbd7(a0)
            move.l  #0,tcba0(a0)
            move.l  #0,tcba1(a0)
            move.l  #0,tcba2(a0)
            move.l  #0,tcba3(a0)
            move.l  #0,tcba4(a0)
            move.l  #0,tcba5(a0)
            move.l  #0,tcba6(a0)
            rts

;==============================================================================
; SCHEDULER (sched)
; Selects the next task to run. If rdytcb is non-null, selects the head of
; the ready queue; otherwise selects the internal Idle Task until a hardware
; timer interrupt wakes a waiting user task.
;==============================================================================
sched:
            move.l  rdytcb,d0       ; Check if any user task is ready
            beq     sched_idle      ; If rdytcb == 0, schedule Idle Task

            move.l  #0,is_idle      ; Running a user task
            bra     disp

sched_idle:
            move.l  #1,is_idle      ; Running the internal Idle Task
            bra     disp

;==============================================================================
; DISPATCHER (disp)
; Restores full CPU state (D0-D7, A0-A7, PC, SR) of the selected task and
; executes RTE to resume execution seamlessly.
;==============================================================================
disp:
            move.l  is_idle,d0
            beq     disp_user
            move.l  #idletcb,a0     ; A0 -> Idle Task TCB
            bra     disp_restore

disp_user:
            move.l  rdytcb,a0       ; A0 -> Selected Ready User TCB

disp_restore:
            ; Restore D1-D7 and A1-A6
            move.l  tcbd1(a0),d1
            move.l  tcbd2(a0),d2
            move.l  tcbd3(a0),d3
            move.l  tcbd4(a0),d4
            move.l  tcbd5(a0),d5
            move.l  tcbd6(a0),d6
            move.l  tcbd7(a0),d7
            move.l  tcba1(a0),a1
            move.l  tcba2(a0),a2
            move.l  tcba3(a0),a3
            move.l  tcba4(a0),a4
            move.l  tcba5(a0),a5
            move.l  tcba6(a0),a6

            ; Restore task's Stack Pointer (A7)
            move.l  tcba7(a0),a7

            ; Reconstruct 68000 exception stack frame (PC then SR) for RTE
            sub.l   #4,sp           ; Push 32-bit Program Counter
            move.l  tcbpc(a0),d0
            move.l  d0,(sp)

            sub.l   #2,sp           ; Push 16-bit Status Register
            move.l  tcbsr(a0),d0
            move.w  d0,(sp)

            ; Restore final working registers D0 and A0
            move.l  tcbd0(a0),d0
            move.l  tcba0(a0),a0

            rte                     ; Return from exception -> enters task!

;------------------------------------------------------------------------------
; INTERNAL IDLE TASK (idle_task)
; Runs only when all user tasks are blocked on timers or mutexes. Enables
; interrupts (handled via SR=$2000) and loops until next timer interrupt.
;------------------------------------------------------------------------------
idle_task:
            bra     idle_task

;==============================================================================
; RTOS KERNEL VARIABLES & STORAGE
;==============================================================================
            DS.W   0
tcblst      ds.b    tcblen*ntcblst  ; Pool of user Task Control Blocks
idletcb     ds.b    tcblen          ; Dedicated TCB for internal Idle Task
mtxlst      ds.b    mtxlen*nmutex   ; Array of system Mutex Control Blocks
rdytcb      ds.l    1               ; Pointer to head of circular Ready List
wttcb       ds.l    1               ; Pointer to head of linear Wait List
a0sav       ds.l    1               ; Temporary save slot for A0 during FLIH
d0sav       ds.l    1               ; Temporary save slot for D0 during FLIH
id          ds.l    1               ; Active interrupt / system call ID
time        ds.l    1               ; Monotonic system timer tick counter
is_idle     ds.l    1               ; Flag: 1 if Idle Task is active, else 0

;==============================================================================
; USER APPLICATION TEST PROGRAMMES (prog1, prog2, prog3)
; Instructions: Uncomment ONLY ONE 'bra progX' line at 'usrcode' to select
;               which test programme executes after Reset.
;               Set Hardware Timer Interrupt 1 to 100ms in EASy68K.
;==============================================================================
            org     usrcode

start_usr:
;            bra     prog1           ; Test 1: Stopwatch (Create Task & Wait Time)
           bra     prog2           ; Test 2: Radiation Monitor (Mutex Exclusion)
;           bra     prog3           ; Test 3: Dynamic Task Creation & Deletion

;------------------------------------------------------------------------------
; SHARED HELPER SUBROUTINE: disp_2hex
; Displays the low byte of D0 as two hexadecimal digits on the rightmost two
; 7-segment displays (sevseg6 = tens/high nibble, sevseg7 = units/low nibble),
; with leading-zero blanking on sevseg6 when high nibble == 0.
;------------------------------------------------------------------------------
disp_2hex:
            move.l  d1,-(sp)        ; Preserve working registers
            move.l  d2,-(sp)
            move.l  a0,-(sp)

            move.l  d0,d1           ; Copy byte value to D1
            and.l   #$0000000F,d1   ; Isolate low nibble (units digit)
            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg7    ; Write units pattern to rightmost digit

            move.l  d0,d1           ; Copy byte value to D1
            lsr.l   #4,d1           ; Shift high nibble into bits 3..0
            and.l   #$0000000F,d1
            beq     d2h_blank       ; Blank leading zero if high nibble == 0

            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg6    ; Write tens pattern to second-from-right digit
            bra     d2h_exit

d2h_blank:
            move.b  #$00,sevseg6    ; Blank unused leading digit ($00 = all off)

d2h_exit:
            move.l  (sp)+,a0
            move.l  (sp)+,d2
            move.l  (sp)+,d1
            rts

; 7-Segment Display Lookup Table (0-F)
kseg:
            dc.b    $3f             ; 0
            dc.b    $06             ; 1
            dc.b    $5b             ; 2
            dc.b    $4f             ; 3
            dc.b    $66             ; 4
            dc.b    $6d             ; 5
            dc.b    $7d             ; 6
            dc.b    $07             ; 7
            dc.b    $7f             ; 8
            dc.b    $67             ; 9
            dc.b    $77             ; A
            dc.b    $7c             ; b
            dc.b    $39             ; C
            dc.b    $5e             ; d
            dc.b    $79             ; E
            dc.b    $71             ; F
            DS.W   0

;******************************************************************************
; TEST PROGRAMME 1 (prog1): STOPWATCH (Testing Create Task & Wait Time)
; - Timer Interrupt 1 set to 100ms.
; - Task 0 spawns Task 1, initialises stopwatch count = 0, and displays two
;   digits on sevseg6/sevseg7 (with leading zero blanked).
; - When p1_running == 1, T0 increments the count (wrapping 00..99 in BCD/hex
;   or 0..59s; here 0..99 decimal seconds) and calls syswttm for 10 ticks (1s).
; - Task 1 polls Pushbutton 0 (active-LOW) and toggles p1_running on each press.
;******************************************************************************
prog1:
            ; Clear all unused 7-segment displays (digits 0..5)
            move.b  #$00,sevseg0
            move.b  #$00,sevseg1
            move.b  #$00,sevseg2
            move.b  #$00,sevseg3
            move.b  #$00,sevseg4
            move.b  #$00,sevseg5

            ; Initialise shared variables
            move.l  #0,p1_running   ; Stopwatch initially paused (0)
            move.l  #0,p1_secs      ; Seconds counter = 0

            ; Spawn Task 1 (Button Monitor) with stack top at $7000
            move.l  #syscr,d0
            move.l  #p1_t1,d1
            move.l  #$00007000,d2
            trap    #sys

p1_t0_loop:
            ; Convert p1_secs (0..99) to packed BCD in D0 for clean decimal display
            move.l  p1_secs,d0
            bsr     p1_bin_to_bcd
            bsr     disp_2hex       ; Display 2-digit seconds with blanking

            ; Check if stopwatch is currently running
            move.l  p1_running,d0
            beq     p1_t0_loop      ; If not running, do nothing & re-check

            ; Running: wait for 10 timer ticks (10 * 100ms = 1.0 second)
            move.l  #syswttm,d0
            move.l  #10,d1
            trap    #sys

            ; Re-verify running flag after wake-up and increment seconds (0..99)
            move.l  p1_running,d0
            beq     p1_t0_loop
            move.l  p1_secs,d0
            add.l   #1,d0
            cmp.l   #100,d0
            bne     p1_store_sec
            move.l  #0,d0           ; Wrap from 99 back to 00
p1_store_sec:
            move.l  d0,p1_secs
            bra     p1_t0_loop

; Helper: Converts binary integer in D0 (0..99) into packed BCD in D0
p1_bin_to_bcd:
            move.l  #0,d1           ; D1 = tens counter
p1_bcd_lp:
            cmp.l   #10,d0
            bmi     p1_bcd_done
            sub.l   #10,d0
            add.l   #1,d1
            bra     p1_bcd_lp
p1_bcd_done:
            lsl.l   #4,d1           ; Shift tens into upper nibble
            or.l    d1,d0           ; Combine tens and units
            rts

; --- Task 1 (prog1): Pushbutton 0 Edge-Detected Toggle ---
p1_t1:
            move.b  sw,d0           ; Wait until Pushbutton 0 is pressed (bit 0 = 0)
            and.l   #$01,d0
            bne     p1_t1

            ; Button pressed: toggle p1_running (0 <-> 1)
            move.l  p1_running,d0
            eor.l   #$01,d0
            move.l  d0,p1_running

p1_t1_rel:
            move.b  sw,d0           ; Wait until Pushbutton 0 is released (bit 0 = 1)
            and.l   #$01,d0
            beq     p1_t1_rel
            bra     p1_t1

            DS.W   0
p1_running  ds.l    1               ; Shared run/pause state (0 = stop, 1 = run)
p1_secs     ds.l    1               ; Elapsed seconds (0..99)

;******************************************************************************
; TEST PROGRAMME 2 (prog2): RADIATION MONITOR (Testing Mutex Synchronisation)
; - Timer Interrupt 1 set to 100ms (100ms per detector sample slice).
; - Mutex 0 protects shared running total 'p2_c'.
; - Task 0 increments detector 'p2_a' and shared 'p2_c' (under Mutex 0).
; - Task 1 increments detector 'p2_b' and shared 'p2_c' (under Mutex 0).
; - If 'p2_c' exceeds critical threshold (p2_crit), RH LED (bit 0) lights.
; - Task 2 waits 80 timer ticks (8.0 seconds), then displays average rate
;   (p2_c / 8 = p2_c >> 3) in hex on the 7-segment display, and verifies
;   mutex integrity: if (a + b - c) > 2, lights LH LED (bit 7) for error.
;******************************************************************************
p2_crit     equ     $00001000       ; Critical radiation threshold

prog2:
            ; Blank 7-segment displays and clear LEDs at start
            move.b  #$00,sevseg0
            move.b  #$00,sevseg1
            move.b  #$00,sevseg2
            move.b  #$00,sevseg3
            move.b  #$00,sevseg4
            move.b  #$00,sevseg5
            move.b  #$00,sevseg6
            move.b  #$00,sevseg7
            move.b  #$00,led

            ; Initialise counters
            move.l  #0,p2_a
            move.l  #0,p2_b
            move.l  #0,p2_c

            ; Initialise Mutex 0 to 1 (available)
            move.l  #sysinmx,d0
            move.l  #0,d1           ; Mutex ID = 0
            move.l  #1,d2           ; Initial value = 1
            trap    #sys

            ; Create Task 1 (Detector B sampler) with stack at $7000
            move.l  #syscr,d0
            move.l  #p2_t1,d1
            move.l  #$00007000,d2
            trap    #sys

            ; Create Task 2 (8-second timer & verifier) with stack at $6000
            move.l  #syscr,d0
            move.l  #p2_t2,d1
            move.l  #$00006000,d2
            trap    #sys

; --- Task 0 (prog2): Detector A Counter ---
p2_t0_loop:
            ; Increment private counter p2_a
            move.l  p2_a,d0
            add.l   #1,d0
            move.l  d0,p2_a

            ; Acquire Mutex 0 before updating shared total p2_c
            move.l  #syswtmx,d0
            move.l  #0,d1           ; Mutex ID = 0
            trap    #sys

            ; Critical section: increment p2_c
            move.l  p2_c,d0
            add.l   #1,d0
            move.l  d0,p2_c

            ; Release Mutex 0
            move.l  #syssgmx,d0
            move.l  #0,d1           ; Mutex ID = 0
            trap    #sys

            ; Check if p2_c exceeded critical threshold -> light RH LED (bit 0)
            move.l  p2_c,d0
            cmp.l   #p2_crit,d0
            bls     p2_t0_loop
            or.b    #$01,led        ; Set RH LED without clearing LH error LED
            bra     p2_t0_loop

; --- Task 1 (prog2): Detector B Counter ---
p2_t1:
            ; Increment private counter p2_b
            move.l  p2_b,d0
            add.l   #1,d0
            move.l  d0,p2_b

            ; Acquire Mutex 0 before updating shared total p2_c
            move.l  #syswtmx,d0
            move.l  #0,d1           ; Mutex ID = 0
            trap    #sys

            ; Critical section: increment p2_c
            move.l  p2_c,d0
            add.l   #1,d0
            move.l  d0,p2_c

            ; Release Mutex 0
            move.l  #syssgmx,d0
            move.l  #0,d1           ; Mutex ID = 0
            trap    #sys

            ; Check if p2_c exceeded critical threshold -> light RH LED (bit 0)
            move.l  p2_c,d0
            cmp.l   #p2_crit,d0
            bls     p2_t1
            or.b    #$01,led        ; Set RH LED
            bra     p2_t1

; --- Task 2 (prog2): 8-Second Measurement Reporter & Integrity Checker ---
p2_t2:
            ; Wait 80 timer ticks (80 * 100ms = 8.0 seconds)
            move.l  #syswttm,d0
            move.l  #80,d1
            trap    #sys

            ; Lock Mutex 0 to read a consistent snapshot of counters
            move.l  #syswtmx,d0
            move.l  #0,d1
            trap    #sys

            ; Compute average count per second = c / 8 (logical right shift by 3)
            move.l  p2_c,d0
            lsr.l   #3,d0
            bsr     p2_disp_hex4    ; Display 16-bit hex result on right 4 digits

            ; Verify exclusion integrity: check if (a + b - c) > 2
            move.l  p2_a,d1
            add.l   p2_b,d1
            sub.l   p2_c,d1         ; D1 = (a + b) - c
            cmp.l   #2,d1
            ble     p2_t2_ok        ; If <= 2, mutex prevented race conditions!

            ; Error detected: light LH LED (bit 7 = $80)
            or.b    #$80,led

p2_t2_ok:
            ; Release Mutex 0 and terminate Task 2 cleanly
            move.l  #syssgmx,d0
            move.l  #0,d1
            trap    #sys

            move.l  #sysdel,d0
            trap    #sys

; Helper: Displays lower 16 bits of D0 in hex across sevseg4..sevseg7
p2_disp_hex4:
            move.l  d0,d1
            and.l   #$0F,d1
            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg7

            move.l  d0,d1
            lsr.l   #4,d1
            and.l   #$0F,d1
            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg6

            move.l  d0,d1
            lsr.l   #8,d1
            and.l   #$0F,d1
            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg5

            move.l  d0,d1
            lsr.l   #8,d1
            lsr.l   #4,d1
            and.l   #$0F,d1
            move.l  #kseg,a0
            add.l   d1,a0
            move.b  (a0),sevseg4
            rts

            DS.W   0
p2_a        ds.l    1               ; Detector A pulse count
p2_b        ds.l    1               ; Detector B pulse count
p2_c        ds.l    1               ; Shared combined pulse count (a + b)

;******************************************************************************
; TEST PROGRAMME 3 (prog3): TASK DELETION & TCB REUSE DEMONSTRATION
; Demonstrates both self-deletion (sysdel) and dynamic TCB slot recycling:
; - Task 0 spawns a temporary worker task (p3_worker) and a persistent LED
;   heartbeat task (p3_heartbeat, flashes LED 7 every 5 ticks).
; - p3_worker counts from 1 to 5 on sevseg7 (1 count per 5 ticks = 0.5s), then
;   calls 'sysdel' to terminate itself and free its TCB slot.
; - Meanwhile, Task 0 waits until p3_worker finishes (p3_done == 1), then
;   proves the TCB slot and stack were cleanly returned to the system by
;   spawning 7 additional concurrent tasks (filling all 8 TCB slots!) and
;   verifying that an 8th creation attempt gracefully returns err_fail (-1),
;   lighting LED 0 to confirm robust error handling.
;******************************************************************************
prog3:
            move.b  #$00,sevseg0
            move.b  #$00,sevseg1
            move.b  #$00,sevseg2
            move.b  #$00,sevseg3
            move.b  #$00,sevseg4
            move.b  #$00,sevseg5
            move.b  #$00,sevseg6
            move.b  #$00,sevseg7
            move.b  #$00,led

            move.l  #0,p3_done

            ; 1. Spawn persistent Heartbeat Task (flashes LED 7)
            move.l  #syscr,d0
            move.l  #p3_heartbeat,d1
            move.l  #$00007000,d2
            trap    #sys

            ; 2. Spawn finite Worker Task (counts 1..5 then calls sysdel)
            move.l  #syscr,d0
            move.l  #p3_worker,d1
            move.l  #$00006800,d2
            trap    #sys

            ; 3. Task 0 waits until Worker Task sets p3_done = 1 and deletes itself
p3_wait_wrk:
            move.l  #syswttm,d0
            move.l  #2,d1
            trap    #sys
            move.l  p3_done,d0
            beq     p3_wait_wrk

            ; Give 2 extra ticks to ensure p3_worker has executed sysdel
            move.l  #syswttm,d0
            move.l  #2,d1
            trap    #sys

            ; 4. Verify TCB slot was freed: spawn 6 dummy tasks (T0 + HB + 6 = 8 TCBs)
            move.l  #6,d4           ; Counter = 6 new tasks
            move.l  #$00006000,d5   ; Initial stack address for dummy tasks
p3_fill_lp:
            move.l  #syscr,d0
            move.l  #p3_dummy,d1
            move.l  d5,d2
            trap    #sys
            cmp.l   #err_ok,d0      ; Confirm TCB allocation succeeded
            bne     p3_err_ind
            sub.l   #$00000200,d5   ; Next dummy stack 512 bytes lower
            sub.l   #1,d4
            bne     p3_fill_lp

            ; 5. Attempt to create a 9th task when all 8 TCBs are full -> must fail!
            move.l  #syscr,d0
            move.l  #p3_dummy,d1
            move.l  #$00005000,d2
            trap    #sys
            cmp.l   #err_fail,d0    ; Expected error code -1
            bne     p3_err_ind

            ; Success! Light LED 0 ($01) to indicate full TCB reuse & overflow check passed
            or.b    #$01,led
            move.b  #$79,sevseg6    ; Display 'E' (End/Pass)
            move.b  #$3f,sevseg7    ; Display '0' (0 errors)

p3_t0_idle:
            move.l  #syswttm,d0
            move.l  #10,d1
            trap    #sys
            bra     p3_t0_idle

p3_err_ind:
            or.b    #$40,led        ; Light LED 6 on unexpected error
            bra     p3_t0_idle

; --- Finite Worker Task: Counts 1..5 on sevseg7, then deletes itself ---
p3_worker:
            move.l  #1,d3           ; Start count at 1
p3_wrk_lp:
            move.l  #kseg,a0
            add.l   d3,a0
            move.b  (a0),sevseg7    ; Display current count (1..5)

            move.l  #syswttm,d0     ; Wait 5 ticks (0.5s)
            move.l  #5,d1
            trap    #sys

            add.l   #1,d3
            cmp.l   #6,d3
            bne     p3_wrk_lp

            ; Signal completion and invoke sysdel to terminate self
            move.l  #1,p3_done
            move.l  #sysdel,d0
            trap    #sys

; --- Persistent Heartbeat Task: Toggles LED 7 continuously ---
p3_heartbeat:
            eor.b   #$80,led        ; Toggle LED 7
            move.l  #syswttm,d0
            move.l  #5,d1
            trap    #sys
            bra     p3_heartbeat

; --- Dummy Task: Holds a TCB slot cleanly while sleeping ---
p3_dummy:
            move.l  #syswttm,d0
            move.l  #50,d1
            trap    #sys
            bra     p3_dummy

            DS.W   0
p3_done     ds.l    1               ; Flag set by p3_worker prior to calling sysdel

            END     res             ; End of file; entry point = Reset Vector
*~Font name~Courier New~
*~Font size~10~
*~Tab type~1~
*~Tab size~4~
