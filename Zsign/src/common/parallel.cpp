#include "parallel.h"
#include <algorithm>
#include <atomic>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>

#ifdef __APPLE__
#include <pthread.h>
#endif

namespace {

struct Job
{
	Job(size_t n, const std::function<void(size_t)>* f) : count(n), fn(f), next(0), done(0) {}

	const size_t count;
	const std::function<void(size_t)>* fn; // valid while an item is left to finish
	std::atomic<size_t> next;
	size_t done; // guarded by mutex
	std::mutex mutex;
	std::condition_variable finished;

	bool HasItems() const { return next.load() < count; }

	void Work()
	{
		size_t completed = 0;
		for (size_t i = next.fetch_add(1); i < count; i = next.fetch_add(1)) {
			(*fn)(i);
			completed++;
		}
		if (completed > 0) {
			std::lock_guard<std::mutex> lock(mutex);
			done += completed;
			if (done == count) {
				finished.notify_all();
			}
		}
	}
};

class Pool
{
public:
	// Never destroyed: its threads live as long as the process.
	static Pool& Shared()
	{
		static Pool* pool = new Pool();
		return *pool;
	}

	size_t Helpers() const { return m_uHelpers; }

	void Add(const std::shared_ptr<Job>& job)
	{
		{
			std::lock_guard<std::mutex> lock(m_mutex);
			m_jobs.push_back(job);
		}
		m_wake.notify_all();
	}

private:
	Pool() : m_uHelpers(0)
	{
		size_t cores = std::max<size_t>(std::thread::hardware_concurrency(), 1);
		for (size_t i = 1; i < std::min<size_t>(cores, 8); i++) {
			try {
				std::thread([this]() { Run(); }).detach();
				m_uHelpers++;
			} catch (...) { // no thread left: the callers do the work
				break;
			}
		}
	}

	void Run()
	{
#ifdef __APPLE__
		pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
		for (;;) {
			std::shared_ptr<Job> job;
			{
				std::unique_lock<std::mutex> lock(m_mutex);
				for (;;) {
					while (!m_jobs.empty() && !m_jobs.back()->HasItems()) {
						m_jobs.pop_back();
					}
					// The latest first: it is the inner loop someone waits for.
					for (auto it = m_jobs.rbegin(); it != m_jobs.rend(); ++it) {
						if ((*it)->HasItems()) {
							job = *it;
							break;
						}
					}
					if (job) {
						break;
					}
					m_wake.wait(lock);
				}
			}
			job->Work();
		}
	}

	size_t m_uHelpers;
	std::mutex m_mutex;
	std::condition_variable m_wake;
	std::deque<std::shared_ptr<Job>> m_jobs;
};

}

void ZParallel::For(size_t count, const std::function<void(size_t)>& fn)
{
	if (count <= 1 || 0 == Pool::Shared().Helpers()) {
		for (size_t i = 0; i < count; i++) {
			fn(i);
		}
		return;
	}

	auto job = std::make_shared<Job>(count, &fn);
	Pool::Shared().Add(job);
	job->Work();

	std::unique_lock<std::mutex> lock(job->mutex);
	job->finished.wait(lock, [&]() { return job->done == job->count; });
}
