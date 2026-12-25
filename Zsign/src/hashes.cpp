#include "hashes.h"
#include "archo.h"
#include "json.h"

#ifdef _WIN32

bool ZKnownHashes::Make(const string&, const string&) { return false; }
bool ZKnownHashes::Load(const string&, const string&) { return false; }
const ZKnownFile* ZKnownHashes::Find(const string&) const { return NULL; }
bool ZKnownHashes::HashSigned(const string&, const ZKnownFile&, string&, string&) { return false; }

#else

static const char kMagic[] = "KSHASH01";

static bool GetStat(const string& strPath, int64_t& nSize, int64_t& nTime)
{
	// A link can lead to a file that is signed.
	struct stat st = { 0 };
	if (0 != lstat(strPath.c_str(), &st) || !S_ISREG(st.st_mode) || st.st_nlink > 1) {
		return false;
	}
#ifdef __APPLE__
	const struct timespec& ts = st.st_mtimespec;
#else
	const struct timespec& ts = st.st_mtim;
#endif
	nSize = (int64_t)st.st_size;
	nTime = (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
	return true;
}

// The saved states are the structures of the system's library. Another version
// of it could lay them out differently: this known one is compared first.
static string Probe()
{
	uint8_t block[64];
	memset(block, 'a', sizeof(block));
	ZSHA1Stream sha1;
	ZSHA256Stream sha256;
	sha1.Update(block, sizeof(block));
	sha256.Update(block, sizeof(block));
	return sha1.Save() + sha256.Save();
}

static void Put(string& strOut, const void* data, size_t size)
{
	strOut.append((const char*)data, size);
}

static void Put(string& strOut, const string& str)
{
	uint32_t uSize = (uint32_t)str.size();
	Put(strOut, &uSize, sizeof(uSize));
	strOut += str;
}

struct Reader
{
	const string& data;
	size_t pos;
	bool ok;

	void Get(void* out, size_t size)
	{
		if (!ok || data.size() - pos < size) {
			ok = false;
			return;
		}
		memcpy(out, data.data() + pos, size);
		pos += size;
	}

	void Get(string& out)
	{
		uint32_t uSize = 0;
		Get(&uSize, sizeof(uSize));
		if (!ok || data.size() - pos < uSize) {
			ok = false;
			return;
		}
		out.assign(data, pos, uSize);
		pos += uSize;
	}
};

bool ZKnownHashes::Read(const string& strPath, bool bMachO, bool bMain, ZKnownFile& known)
{
	if (!GetStat(strPath, known.nSize, known.nTime)) {
		return false;
	}

	if (!bMachO) {
		known.uKind = ZKnownFile::RESOURCE;
		if (!ZSHA::SHAFile(strPath.c_str(), known.strSHA1, known.strSHA256)) {
			return false;
		}
	} else {
		known.uKind = ZKnownFile::OTHER_MACHO;
		int fd = open(strPath.c_str(), O_RDONLY);
		if (fd < 0) {
			return false;
		}
		// Private: the changes to the load commands stay in memory.
		size_t sSize = (size_t)known.nSize;
		void* pMap = mmap(NULL, sSize, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
		close(fd);
		if (MAP_FAILED == pMap) {
			return false;
		}
		uint8_t* pBase = (uint8_t*)pMap;
		uint32_t uMagic = *(uint32_t*)pBase;
		ZArchO archo;
		if ((MH_MAGIC == uMagic || MH_MAGIC_64 == uMagic) && sSize <= 0xFFFFFFFFu &&
			archo.Init(pBase, (uint32_t)sSize) &&
			NULL != archo.m_pCodeSignSegment && NULL != archo.m_pLinkEditSegment && archo.m_uCodeLength < sSize) {
			uint32_t uCode = archo.m_uCodeLength;
			uint32_t uPages = (uint32_t)(((uint64_t)uCode + 4095) / 4096);
			uint64_t uHeader = (uint64_t)archo.m_uHeaderSize + archo.m_pHeader->sizeofcmds + max(archo.m_uLoadCommandsFreeSpace, (uint32_t)4096);
			if (uHeader < uCode) {
				known.uKind = ZKnownFile::MACHO;
				known.uCodeLength = uCode;
				known.uHeaderLength = (uint32_t)uHeader;
				// Whether the new signature fits is only sure once it is made.
				// When in doubt there will be more room than needed.
				if (sSize - uCode < (uint64_t)uPages * 32 + 24 * 1024) {
					known.bGrow = archo.GrowCodeSignSpace() > 0;
				}
				known.strHeaderSHA256.resize(32);
				ZSHA::Digest256(pBase, (size_t)uHeader, (uint8_t*)&known.strHeaderSHA256[0]);
				known.strPages.resize((size_t)uPages * 32);

				const uint32_t uPart = 256;
				const size_t uStreams = bMain ? 0 : 2; // no list holds the main executable
				ZParallel::For(uStreams + (uPages + uPart - 1) / uPart, [&](size_t i) {
					const size_t sPrefix = uCode & ~63u;
					if (i < uStreams) {
						if (0 == i) {
							ZSHA1Stream sha1;
							sha1.Update(pBase, sPrefix);
							known.strState1 = sha1.Save();
						} else {
							ZSHA256Stream sha256;
							sha256.Update(pBase, sPrefix);
							known.strState256 = sha256.Save();
						}
						return;
					}
					size_t sBegin = (i - uStreams) * uPart * 4096;
					size_t sPart = min((size_t)uCode - sBegin, (size_t)uPart * 4096);
					ZFile::WillRead(pBase + sBegin, sPart);
					ZSHA::Pages256(pBase + sBegin, sPart, 4096, (uint8_t*)&known.strPages[sBegin / 4096 * 32]);
				});
			}
		}
		munmap(pMap, sSize);
	}

	// Changed while it was read?
	int64_t nSize = 0;
	int64_t nTime = 0;
	return GetStat(strPath, nSize, nTime) && nSize == known.nSize && nTime == known.nTime;
}

bool ZKnownHashes::Make(const string& strAppFolder, const string& strFile)
{
	jvalue jvInfo;
	jvInfo.read_plist_from_file("%s/Info.plist", strAppFolder.c_str());
	string strMain = strAppFolder + "/" + jvInfo["CFBundleExecutable"].as_string();

	vector<pair<int64_t, string>> arrFiles;
	ZFile::EnumFolder(strAppFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		int64_t nSize = 0;
		int64_t nTime = 0;
		if (!bFolder && GetStat(strPath, nSize, nTime)) {
			arrFiles.push_back(make_pair(nSize, strPath));
		}
		return false;
	});
	if (arrFiles.empty()) {
		return false;
	}
	sort(arrFiles.rbegin(), arrFiles.rend()); // the biggest first, see ZBundle::HashFiles

	vector<ZKnownFile> arrKnown(arrFiles.size());
	vector<uint8_t> arrRead(arrFiles.size(), 0);
	ZParallel::For(arrFiles.size(), [&](size_t i) {
		const string& strPath = arrFiles[i].second;
		bool bMachO = ZArchO::IsSignedAsMachO(strPath);
		arrRead[i] = Read(strPath, bMachO, strPath == strMain, arrKnown[i]) ? 1 : 0;
	});

	string strData;
	Put(strData, Probe());
	for (size_t i = 0; i < arrFiles.size(); i++) {
		if (!arrRead[i]) {
			continue;
		}
		const ZKnownFile& known = arrKnown[i];
		Put(strData, arrFiles[i].second.substr(strAppFolder.size() + 1));
		Put(strData, &known.uKind, 1);
		Put(strData, &known.nSize, 8);
		Put(strData, &known.nTime, 8);
		if (ZKnownFile::RESOURCE == known.uKind) {
			Put(strData, known.strSHA1);
			Put(strData, known.strSHA256);
		} else if (ZKnownFile::MACHO == known.uKind) {
			uint8_t uGrow = known.bGrow ? 1 : 0;
			Put(strData, &known.uHeaderLength, 4);
			Put(strData, &known.uCodeLength, 4);
			Put(strData, &uGrow, 1);
			Put(strData, known.strPages);
			Put(strData, known.strHeaderSHA256);
			Put(strData, known.strState1);
			Put(strData, known.strState256);
		}
	}

	string strSHA256;
	ZSHA::SHA256(strData, strSHA256);
	string strTemp = strFile + ".tmp";
	if (!ZFile::WriteFile(strTemp.c_str(), string(kMagic, 8) + strSHA256 + strData) || 0 != rename(strTemp.c_str(), strFile.c_str())) {
		ZFile::RemoveFile(strTemp.c_str());
		return false;
	}
	return true;
}

bool ZKnownHashes::Load(const string& strFile, const string& strAppFolder)
{
	m_mapFiles.clear();
	m_strAppFolder = strAppFolder;

	string strAll;
	if (strFile.empty() || !ZFile::IsFileExists(strFile.c_str()) || !ZFile::ReadFile(strFile.c_str(), strAll) ||
		strAll.size() < 40 || 0 != strAll.compare(0, 8, kMagic, 8)) {
		return false;
	}
	uint8_t hash[32];
	ZSHA::Digest256((const uint8_t*)strAll.data() + 40, strAll.size() - 40, hash);
	if (0 != memcmp(hash, strAll.data() + 8, 32)) {
		return false;
	}

	Reader reader = { strAll, 40, true };
	string strProbe;
	reader.Get(strProbe);
	if (!reader.ok || strProbe != Probe()) {
		return false;
	}
	while (reader.ok && reader.pos < strAll.size()) {
		string strPath;
		ZKnownFile known;
		reader.Get(strPath);
		reader.Get(&known.uKind, 1);
		reader.Get(&known.nSize, 8);
		reader.Get(&known.nTime, 8);
		if (ZKnownFile::RESOURCE == known.uKind) {
			reader.Get(known.strSHA1);
			reader.Get(known.strSHA256);
		} else if (ZKnownFile::MACHO == known.uKind) {
			uint8_t uGrow = 0;
			reader.Get(&known.uHeaderLength, 4);
			reader.Get(&known.uCodeLength, 4);
			reader.Get(&uGrow, 1);
			known.bGrow = 0 != uGrow;
			reader.Get(known.strPages);
			reader.Get(known.strHeaderSHA256);
			reader.Get(known.strState1);
			reader.Get(known.strState256);
		}
		if (reader.ok) {
			m_mapFiles[strPath] = std::move(known);
		}
	}
	if (!reader.ok) {
		m_mapFiles.clear();
	}
	return reader.ok;
}

const ZKnownFile* ZKnownHashes::Find(const string& strPath) const
{
	if (m_mapFiles.empty() || strPath.size() <= m_strAppFolder.size() + 1 ||
		0 != strPath.compare(0, m_strAppFolder.size(), m_strAppFolder)) {
		return NULL;
	}
	auto it = m_mapFiles.find(strPath.substr(m_strAppFolder.size() + 1));
	int64_t nSize = 0;
	int64_t nTime = 0;
	if (it == m_mapFiles.end() || !GetStat(strPath, nSize, nTime) ||
		nSize != it->second.nSize || nTime != it->second.nTime) {
		return NULL;
	}
	return &it->second;
}

bool ZKnownHashes::HashSigned(const string& strPath, const ZKnownFile& known, string& strSHA1, string& strSHA256)
{
	ZSHA1Stream sha1;
	ZSHA256Stream sha256;
	if (ZKnownFile::MACHO != known.uKind || !sha1.Load(known.strState1) || !sha256.Load(known.strState256)) {
		return false;
	}
	size_t sSize = 0;
	uint8_t* pBase = (uint8_t*)ZFile::MapFile(strPath.c_str(), 0, 0, &sSize, true);
	if (NULL == pBase) {
		return false;
	}
	bool bSame = false;
	if (sSize > known.uCodeLength) {
		uint8_t hash[32];
		ZSHA::Digest256(pBase, known.uHeaderLength, hash);
		bSame = 32 == known.strHeaderSHA256.size() && 0 == memcmp(hash, known.strHeaderSHA256.data(), 32);
		if (bSame) {
			size_t sPrefix = known.uCodeLength & ~63u;
			sha1.Update(pBase + sPrefix, sSize - sPrefix);
			sha256.Update(pBase + sPrefix, sSize - sPrefix);
			strSHA1 = sha1.Final();
			strSHA256 = sha256.Final();
		}
	}
	ZFile::UnmapFile(pBase, sSize);
	return bSame;
}

#endif
