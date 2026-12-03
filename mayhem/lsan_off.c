/* Leaks are not the bug class this fleet fuzzes for; keep ASan/UBSan, turn LeakSanitizer off. */
int __lsan_is_turned_off (void);
int __lsan_is_turned_off (void) { return 1; }
