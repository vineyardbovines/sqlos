; SNAKE, WITH RECURSION. All rules and rendering below are guest instructions.
; 8 x 6 interior, 48 cells. RAM map is documented in docs/snake.md.
; Constants in comments are not interpreted by the host.
start:
LI R0, 0
LI R1, 32
LI R3, 1
LI R4, 32
LI R5, 140
LI R6, 6
clear_row:
LI R2, 8
clear_board:
STORE R1, R0
STORE R5, R4
ADD R1, R1, R3
ADD R5, R5, R3
SUB R2, R2, R3
JNZ R2, clear_board
LI R2, 3
ADD R5, R5, R2
SUB R6, R6, R3
JNZ R6, clear_row
LI R0, 111
LI R1, 163
STORE R1, R0
LI R1, 164
STORE R1, R0
LI R0, 64
LI R1, 165
STORE R1, R0
LI R0, 1
LI R1, 1
STORE R1, R0
LI R0, 19
LI R1, 2
STORE R1, R0
LI R0, 3
LI R1, 3
STORE R1, R0
LI R0, 0
LI R1, 4
STORE R1, R0
LI R1, 7
STORE R1, R0
LI R1, 10
STORE R1, R0
LI R0, 2
LI R1, 11
STORE R1, R0
LI R0, 7
LI R1, 6
STORE R1, R0
LI R0, 17
LI R1, 80
STORE R1, R0
LI R0, 18
LI R1, 81
STORE R1, R0
LI R0, 19
LI R1, 82
STORE R1, R0
LI R0, 1
LI R1, 49
STORE R1, R0
LI R1, 50
STORE R1, R0
LI R1, 51
STORE R1, R0
JMP place_food

wait_key:
LI R7, 4
LI R0, 0
LI R1, 0
LI R2, 1
TRAP
LI R1, 0
LOAD R0, R1
LI R1, 113
SUB R1, R0, R1
JZ R1, quit
LI R1, 114
SUB R1, R0, R1
JZ R1, start
LI R1, 7
LOAD R1, R1
JNZ R1, wait_key
LI R1, 119
SUB R1, R0, R1
JZ R1, up
LI R1, 115
SUB R1, R0, R1
JZ R1, down
LI R1, 97
SUB R1, R0, R1
JZ R1, left
LI R1, 100
SUB R1, R0, R1
JZ R1, right
JMP wait_key
up:
LI R0, -8
JMP direction
 down:
LI R0, 8
JMP direction
left:
LI R0, -1
JMP direction
right:
LI R0, 1
direction:
LI R1, 1
LOAD R2, R1
ADD R3, R0, R2
JNZ R3, accept_direction
MOV R0, R2
accept_direction:
STORE R1, R0
LI R1, 2
LOAD R2, R1
LI R1, 18
STORE R1, R2
LI R3, 8
MOD R3, R2, R3
LI R4, 1
SUB R4, R0, R4
JNZ R4, check_left
LI R4, 7
SUB R4, R3, R4
JZ R4, wall_collision
check_left:
LI R4, -1
SUB R4, R0, R4
JNZ R4, vertical_bounds
JZ R3, wall_collision
vertical_bounds:
ADD R2, R2, R0
LI R3, 0
JLT R2, R3, wall_collision
LI R3, 48
JLT R2, R3, position_ok
JMP wall_collision
position_ok:
LI R1, 8
STORE R1, R2
LI R1, 5
LOAD R3, R1
SUB R3, R2, R3
LI R4, 0
JNZ R3, save_growth
LI R4, 1
save_growth:
LI R1, 9
STORE R1, R4
LI R1, 10
LOAD R3, R1
LI R1, 80
ADD R1, R1, R3
LOAD R3, R1
LI R1, 13
STORE R1, R3
LI R1, 32
ADD R1, R1, R2
LOAD R1, R1
JZ R1, move
JNZ R4, self_collision
SUB R1, R3, R2
JNZ R1, self_collision
move:
JNZ R4, grow
LI R1, 32
ADD R1, R1, R3
LI R0, 0
STORE R1, R0
LI R1, 10
LOAD R0, R1
LI R3, 1
ADD R0, R0, R3
LI R3, 48
MOD R0, R0, R3
STORE R1, R0
JMP move_head
grow:
LI R1, 3
LOAD R0, R1
LI R3, 1
ADD R0, R0, R3
STORE R1, R0
LI R1, 4
LOAD R0, R1
ADD R0, R0, R3
STORE R1, R0
move_head:
LI R1, 11
LOAD R0, R1
LI R3, 1
ADD R0, R0, R3
LI R3, 48
MOD R0, R0, R3
STORE R1, R0
LI R1, 80
ADD R1, R1, R0
STORE R1, R2
LI R1, 32
ADD R1, R1, R2
LI R0, 1
STORE R1, R0
LI R1, 2
STORE R1, R2
LI R1, 9
LOAD R0, R1
JNZ R0, paint_heads
LI R0, 13
LOAD R0, R0
LI R1, 8
DIV R2, R0, R1
MOD R0, R0, R1
LI R1, 11
MUL R2, R2, R1
ADD R2, R2, R0
LI R1, 140
ADD R2, R2, R1
LI R0, 32
STORE R2, R0
paint_heads:
LI R0, 18
LOAD R0, R0
LI R1, 8
DIV R2, R0, R1
MOD R0, R0, R1
LI R1, 11
MUL R2, R2, R1
ADD R2, R2, R0
LI R1, 140
ADD R2, R2, R1
LI R0, 111
STORE R2, R0
LI R0, 2
LOAD R0, R0
LI R1, 8
DIV R2, R0, R1
MOD R0, R0, R1
LI R1, 11
MUL R2, R2, R1
ADD R2, R2, R0
LI R1, 140
ADD R2, R2, R1
LI R0, 64
STORE R2, R0
LI R1, 9
LOAD R0, R1
JNZ R0, place_food
JMP render

place_food:
LI R1, 3
LOAD R0, R1
LI R2, 48
SUB R0, R0, R2
JZ R0, victory
LI R1, 6
LOAD R0, R1
LI R2, 17
MUL R0, R0, R2
LI R2, 11
ADD R0, R0, R2
LI R2, 48
MOD R0, R0, R2
STORE R1, R0
food_probe:
LI R1, 32
ADD R1, R1, R0
LOAD R1, R1
JZ R1, found_food
LI R1, 1
ADD R0, R0, R1
MOD R0, R0, R2
JMP food_probe
found_food:
LI R1, 5
STORE R1, R0
LI R0, 5
LOAD R0, R0
LI R1, 8
DIV R2, R0, R1
MOD R0, R0, R1
LI R1, 11
MUL R2, R2, R1
ADD R2, R2, R0
LI R1, 140
ADD R2, R2, R1
LI R0, 42
STORE R2, R0
JMP render
victory:
LI R0, 3
LI R1, 7
STORE R1, R0
LI R0, -1
LI R1, 5
STORE R1, R0
JMP render
wall_collision:
LI R0, 1
LI R1, 7
STORE R1, R0
JMP render
self_collision:
LI R0, 2
LI R1, 7
STORE R1, R0

render:
LI R1, 4
LOAD R0, R1
LI R1, 10
DIV R2, R0, R1
MOD R3, R0, R1
LI R1, 48
ADD R2, R2, R1
ADD R3, R3, R1
LI R1, 252
STORE R1, R2
LI R1, 253
STORE R1, R3
LI R7, 1
LI R0, 1
LI R1, 216
LI R2, 94
TRAP
LI R7, 1
LI R0, 1
LI R1, 128
LI R2, 88
TRAP
LI R1, 7
LOAD R0, R1
JZ R0, wait_key
LI R1, 1
SUB R1, R0, R1
JZ R1, print_wall
LI R1, 2
SUB R1, R0, R1
JZ R1, print_self
LI R7, 1
LI R0, 1
LI R1, 515
LI R2, 40
TRAP
JMP wait_key
print_wall:
LI R7, 1
LI R0, 1
LI R1, 468
LI R2, 47
TRAP
JMP wait_key
print_self:
LI R7, 1
LI R0, 1
LI R1, 310
LI R2, 48
TRAP
JMP wait_key
quit:
LI R7, 0
LI R0, 0
TRAP

.text 216 "\u001b[2J\u001b[HSNAKE, WITH RECURSION\nScore: 00\nWASD/arrows: move | R: restart | U: rollback | Q: quit\n"
.text 310 "Foreign key violation: head references own ass.\n"
.text 468 "Wall collision. U: undo that turn; R: restart.\n"
.text 515 "All rows occupied. You win! R: restart.\n"
.text 128 "##########\n#        #\n#        #\n#        #\n#        #\n#        #\n#        #\n##########\n"
