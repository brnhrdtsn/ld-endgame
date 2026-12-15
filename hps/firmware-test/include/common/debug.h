#pragma once
extern unsigned firmware_errors;
#define ERROR(...) (++firmware_errors)
#define VERBOSE(...) ((void)0)
#define INFO(...) ((void)0)
#define WARN(...) ((void)0)

#define NOTICE(...) ((void)0)
