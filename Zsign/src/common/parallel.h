#pragma once
#include <stddef.h>
#include <functional>

class ZParallel
{
public:
	// Runs fn(0) ... fn(count - 1) on all cores and returns when all are done.
	// Can be called from inside another ZParallel::For: the caller always works
	// on its own items, so it never waits for a free thread.
	static void For(size_t count, const std::function<void(size_t)>& fn);
};
