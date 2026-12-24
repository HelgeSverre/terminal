#!/bin/bash
# Demo of Kitty's text sizing protocol (OSC 66): scale, fractions, width.
# Run it in a terminal that implements the protocol: bash docs/examples/text-sizing-demo.sh
big() { printf '\e]66;%s;%s\a' "$1" "$2"; }
label() { printf '\e[2m%s\e[0m\n' "$1"; }
clear

label '1. Scale: s=2, s=3, s=4'
big s=2 'Double sized text'; printf '\n\n'
printf '\e[1;38;5;208m'; big s=3 'Triple, bold'; printf '\e[0m\n\n\n'
printf '\e[38;5;45m'; big s=4 'Four'; printf '\e[0m'; printf ' <- normal text beside the first row\n\n\n\n\n'

label '2. Normal text printed on the later rows of a block goes after it'
printf '\e[38;5;141m'; big s=3 'A'; printf '\e[0m'; printf ' first row\nsecond row\nthird row\n\n'

label '3. Decorations and colours follow the block: underline, strike, reverse'
printf '\e[4m'; big s=2 'under'; printf '\e[0m '
printf '\e[9m'; big s=2 'strike'; printf '\e[0m '
printf '\e[7m'; big s=2 'reverse'; printf '\e[0m\n\n\n'

label '4. Fractions: n=1:d=2 is half size in the same cells'
printf 'E = mc'; big 'n=1:d=2' '2'; printf '     H'; big 'n=1:d=2:v=1' '2'; printf 'O     x'
big 'n=1:d=2:w=1' 'n+'; big 'n=1:d=2:w=1' '1 '; printf '   '
big 'n=1:d=2:w=1' 'Ha'; big 'n=1:d=2:w=1' 'lf'; big 'n=1:d=2:w=1' ' s'; big 'n=1:d=2:w=1' 'iz'; big 'n=1:d=2:w=1' 'e '
big 'n=1:d=2:w=1' 'te'; big 'n=1:d=2:w=1' 'xt'; printf ' (two letters per cell)\n\n'

label '5. Alignment of half-size text in a 4x2 block, labelled v then h: v 0 top, 1 bottom, 2 centre; h 0 left, 1 right, 2 centre'
for v in 0 1 2; do
  for h in 0 1 2; do
    printf '\e[48;5;%dm' $((236 + (v * 3 + h) % 2 * 2)); big "s=2:w=2:n=1:d=2:v=$v:h=$h" "$v$h"; printf '\e[0m '
  done
  printf '\n\n'
done
printf '\n'

label '6. Normal size with half a line of space above and below (s=2:w=1:n=1:d=2:v=2, two letters per block)'
printf '\e[48;5;238m'; for pair in ' p' 'ad' 'de' 'd ' 'li' 'ne' '  '; do big 's=2:w=1:n=1:d=2:v=2' "$pair"; done; printf '\e[0m\n\n\n'

label '7. Width only (already in 0.7.x): w=2 gives one character two cells'
printf '|'; big w=2 '→'; printf '|'; big w=2 'a'; printf '|'; big w=1 '🐈'; printf '|\n\n'

label '8. Wide characters and emoji scale too'
big s=2 '界 🐈 é '; big s=2 'e'; printf '\xcc\x81 <- e, then a combining accent sent after the block\n\n\n'

printf '\e[2mNarrow the window and widen it again: large text wraps whole, then comes back. Press any key to close.\e[0m'
# A resize interrupts read; only a key ends the demo.
until read -rsn1; do :; done
