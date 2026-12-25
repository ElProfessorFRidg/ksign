#include "bundle.h"
#include "base64.h"
#include "common.h"
#include "macho.h"
#include "sys/stat.h"
#include "sys/types.h"
#include <atomic>

ZBundle::ZBundle()
{
	m_pSignAssets = NULL;
	m_pSignAsset = NULL;
	m_bForceSign = false;
	m_bWeakInject = false;
	m_bRemoveProvision = false;
	m_bEnableDocuments = false;
	m_bRemoveExtensions = false;
	m_bRemoveWatchApp = false;
	m_bRemoveUISupportedDevices = false;
}

bool ZBundle::FindAppFolder(const string& strFolder, string& strAppFolder)
{
	if (ZFile::IsPathSuffix(strFolder, ".app") || ZFile::IsPathSuffix(strFolder, ".appex")) {
		strAppFolder = strFolder;
		return true;
	}

	ZFile::EnumFolder(strFolder.c_str(), true, [&](bool bFolder, const string& strPath) {
		string strName = ZUtil::GetBaseName(strPath.c_str());
		if ("__MACOSX" == strName) {
			return true;
		}
		return false;
	}, [&](bool bFolder, const string& strPath) {
		if (bFolder) {
			if (ZFile::IsPathSuffix(strPath, ".app") || ZFile::IsPathSuffix(strPath, ".appex")) {
				strAppFolder = strPath;
				return true;
			}
		}
		return false;
	});

	return (!strAppFolder.empty());
}

bool ZBundle::GetSignFolderInfo(const string& strFolder, jvalue& jvNode, bool bGetName)
{
	string strInfoPlistData;
	string strInfoPlistPath = strFolder + "/Info.plist";
	ZFile::ReadFile(strInfoPlistPath.c_str(), strInfoPlistData);

	jvalue jvInfo;
	jvInfo.read_plist(strInfoPlistData);
	string strBundleId = jvInfo["CFBundleIdentifier"];
	string strBundleExe = jvInfo["CFBundleExecutable"];
	string strBundleVersion = jvInfo["CFBundleVersion"];
	if (strBundleId.empty() || strBundleExe.empty()) {
		return false;
	}

	string strInfoSHA1;
	string strInfoSHA256;
	ZSHA::SHABase64(strInfoPlistData, strInfoSHA1, strInfoSHA256);

	jvNode["bundle_id"] = strBundleId;
	jvNode["bundle_version"] = strBundleVersion;
	jvNode["bundle_executable"] = strBundleExe;
	jvNode["sha1"] = strInfoSHA1;
	jvNode["sha256"] = strInfoSHA256;
	if (!jvNode.has("path")) {
		jvNode["path"] = strFolder.substr(m_strAppFolder.size() + 1);
	}

	if (bGetName) {
		string strBundleName = jvInfo["CFBundleDisplayName"];
		if (strBundleName.empty()) {
			strBundleName = jvInfo["CFBundleName"].as_cstr();
		}
		jvNode["name"] = strBundleName;
	}

	return true;
}

bool ZBundle::HashFile(const string& strFile, bool bKeep, string& strSHA1Base64, string& strSHA256Base64)
{
	if (bKeep) {
		lock_guard<mutex> lock(m_hashMutex);
		auto it = m_mapHashes.find(strFile);
		if (it != m_mapHashes.end()) {
			strSHA1Base64 = it->second.first;
			strSHA256Base64 = it->second.second;
			return true;
		}
	}
	bool bRet = true;
	const ZKnownFile* pKnown = m_known.Find(strFile);
	if (NULL != pKnown && ZKnownFile::RESOURCE == pKnown->uKind) {
		jbase64 b64;
		strSHA1Base64 = b64.encode(pKnown->strSHA1);
		strSHA256Base64 = b64.encode(pKnown->strSHA256);
	} else {
		bRet = ZSHA::SHABase64File(strFile.c_str(), strSHA1Base64, strSHA256Base64);
	}
	if (bKeep && bRet) {
		lock_guard<mutex> lock(m_hashMutex);
		m_mapHashes[strFile] = make_pair(strSHA1Base64, strSHA256Base64);
	}
	return bRet;
}

// The bundle around a signed binary lists it: its hash, without reading it again.
void ZBundle::KeepSignedHash(const string& strFile, const ZKnownFile& known)
{
	jbase64 b64;
	string strSHA1;
	string strSHA256;
	if (ZKnownHashes::HashSigned(strFile, known, strSHA1, strSHA256)) {
		pair<string, string> hashes(b64.encode(strSHA1), b64.encode(strSHA256));
		lock_guard<mutex> lock(m_hashMutex);
		m_mapHashes[strFile] = hashes;
	}
}

// Hashes files on all cores, the biggest first: one of them started last would
// keep a single core busy while the others wait. Empty paths are skipped.
void ZBundle::HashFiles(const vector<string>& arrPaths, bool bKeep, vector<pair<string, string>>& arrHashes)
{
	const int64_t nBig = 256 * 1024;
	vector<pair<int64_t, size_t>> arrBig;
	vector<size_t> arrSmall;
	for (size_t i = 0; i < arrPaths.size(); i++) {
		if (arrPaths[i].empty()) {
			continue;
		}
		if (bKeep) {
			lock_guard<mutex> lock(m_hashMutex);
			auto it = m_mapHashes.find(arrPaths[i]);
			if (it != m_mapHashes.end()) {
				arrHashes[i] = it->second;
				continue;
			}
		}
		const ZKnownFile* pKnown = m_known.Find(arrPaths[i]);
		if (NULL != pKnown && ZKnownFile::RESOURCE == pKnown->uKind) {
			HashFile(arrPaths[i], bKeep, arrHashes[i].first, arrHashes[i].second);
			continue;
		}
		int64_t nSize = ZFile::GetFileSize(arrPaths[i].c_str());
		if (nSize >= nBig) {
			arrBig.push_back(make_pair(nSize, i));
		} else {
			arrSmall.push_back(i);
		}
	}
	sort(arrBig.rbegin(), arrBig.rend());

	const size_t uPart = 8; // small files go by groups
	size_t uGroups = (arrSmall.size() + uPart - 1) / uPart;
	ZParallel::For(arrBig.size() + uGroups, [&](size_t n) {
		if (n < arrBig.size()) {
			size_t i = arrBig[n].second;
			HashFile(arrPaths[i], bKeep, arrHashes[i].first, arrHashes[i].second);
			return;
		}
		size_t uBegin = (n - arrBig.size()) * uPart;
		for (size_t k = uBegin; k < min(arrSmall.size(), uBegin + uPart); k++) {
			size_t i = arrSmall[k];
			HashFile(arrPaths[i], bKeep, arrHashes[i].first, arrHashes[i].second);
		}
	});
}

// Files of the app that signing does not change: they can be hashed while the
// bundles inside the app are signed, instead of after the last one.
void ZBundle::HashUnchangedFiles(jvalue& jvRoot)
{
	set<string> setChanged;
	setChanged.insert(jvRoot["bundle_executable"].as_string());
	setChanged.insert("embedded.mobileprovision");
	setChanged.insert("_CodeSignature/CodeResources");
	for (size_t i = 0; i < jvRoot["files"].size(); i++) {
		setChanged.insert(jvRoot["files"][i].as_string());
	}
	// What is inside a bundle is hashed with this bundle.
	vector<string> arrBundles;
	for (size_t i = 0; jvRoot.has("folders") && i < jvRoot["folders"].size(); i++) {
		arrBundles.push_back(m_strAppFolder + "/" + jvRoot["folders"][i]["path"].as_string());
	}

	vector<string> arrPaths;
	ZFile::EnumFolder(m_strAppFolder.c_str(), true,
		[&](bool bFolder, const string& strPath) {
			return bFolder && find(arrBundles.begin(), arrBundles.end(), strPath) != arrBundles.end();
		},
		[&](bool bFolder, const string& strPath) {
			if (!bFolder && 0 == setChanged.count(strPath.substr(m_strAppFolder.size() + 1))) {
#ifndef _WIN32
				// A link can lead to a file that is signed.
				struct stat st = { 0 };
				if (0 != lstat(strPath.c_str(), &st) || !S_ISREG(st.st_mode) || st.st_nlink > 1) {
					return false;
				}
#endif
				arrPaths.push_back(strPath);
			}
			return false;
		});
	vector<pair<string, string>> arrHashes(arrPaths.size());
	HashFiles(arrPaths, true, arrHashes);
}

bool ZBundle::GetObjectsToSign(const string& strFolder, jvalue& jvInfo)
{
	// Bundles and files, in one walk.
	vector<string> allBundles;
	vector<string> arrPaths;
	ZFile::EnumFolder(strFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		if (bFolder) {
			if (ZFile::IsPathSuffix(strPath, ".app") ||
				ZFile::IsPathSuffix(strPath, ".appex") ||
				ZFile::IsPathSuffix(strPath, ".framework") ||
				ZFile::IsPathSuffix(strPath, ".xctest")) {
				allBundles.push_back(strPath);
			}
		} else {
			arrPaths.push_back(strPath);
		}
		return false;
	});
	
	sort(allBundles.begin(), allBundles.end(), [](const string& a, const string& b) {
		size_t depthA = count(a.begin(), a.end(), '/');
		size_t depthB = count(b.begin(), b.end(), '/');
		// deeper paths first
		return depthA > depthB;
	});
	
	for (const string& bundlePath : allBundles) {
		jvalue jvNode;
		if (GetSignFolderInfo(bundlePath, jvNode)) {
			jvInfo["folders"].push_back(jvNode);
		}
	}
	
	// Thousands of files to open, only to read four bytes.
	vector<uint8_t> arrIsMachO(arrPaths.size(), 0);
	const size_t uPart = 64;
	ZParallel::For((arrPaths.size() + uPart - 1) / uPart, [&](size_t part) {
		size_t uEnd = min(arrPaths.size(), (part + 1) * uPart);
		for (size_t i = part * uPart; i < uEnd; i++) {
			const ZKnownFile* pKnown = m_known.Find(arrPaths[i]);
			bool bMachO = (NULL != pKnown) ? ZKnownFile::RESOURCE != pKnown->uKind : ZArchO::IsSignedAsMachO(arrPaths[i]);
			arrIsMachO[i] = bMachO ? 1 : 0;
		}
	});

	for (size_t i = 0; i < arrPaths.size(); i++) {
		if (arrIsMachO[i]) {
			jvInfo["files"].push_back(arrPaths[i].substr(m_strAppFolder.size() + 1));
		}
	}

	return true;
}

bool ZBundle::GenerateCodeResources(const string& strFolder, jvalue& jvCodeRes)
{
	set<string> setFiles;
	ZFile::EnumFolder(strFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		if (!bFolder) {
			string strNode = strPath.substr(strFolder.size() + 1);
			ZUtil::StringReplace(strNode, "\\", "/");
			setFiles.insert(strNode);
		}
		return false;
	});

	jvalue jvInfo;
	jvInfo.read_plist_from_file("%s/Info.plist", strFolder.c_str());
	string strBundleExe = jvInfo["CFBundleExecutable"];

#ifdef _WIN32
	iconv ic;
	strBundleExe = ic.U82A(strBundleExe);
#endif

	setFiles.erase("_CodeSignature/CodeResources");
	setFiles.erase(strBundleExe);
	
	jvCodeRes.clear();
	jvCodeRes["files"] = jvalue(jvalue::E_OBJECT);
	jvCodeRes["files2"] = jvalue(jvalue::E_OBJECT);

	// Hash everything first, on all cores. A bundle hashes the files of the
	// bundles inside it again: they are final by then, their hashes are kept.
	// (With several profiles, embedded.mobileprovision is written afterwards.)
	const vector<string> arrFiles(setFiles.begin(), setFiles.end());
	const bool bKeep = (NULL == m_pSignAssets);
	vector<pair<string, string>> arrHashes(arrFiles.size());
	vector<string> arrPaths;
	arrPaths.reserve(arrFiles.size());
	for (const string& strFile : arrFiles) {
		bool bSkip = m_bRemoveProvision && strFile == "embedded.mobileprovision";
		arrPaths.push_back(bSkip ? "" : strFolder + "/" + strFile);
	}
	HashFiles(arrPaths, bKeep, arrHashes);

	jvalue& jvFiles = jvCodeRes["files"];
	jvalue& jvFiles2 = jvCodeRes["files2"];

	for (size_t i = 0; i < arrFiles.size(); i++) {
		string strKey = arrFiles[i];
		if (m_bRemoveProvision && strKey == "embedded.mobileprovision") {
			string strProvFile = strFolder + "/embedded.mobileprovision";
			remove(strProvFile.c_str());
			ZLog::Print(">>> Removed embedded.mobileprovision\n");
			continue;
		}

		const string& strSHA1Base64 = arrHashes[i].first;
		const string& strSHA256Base64 = arrHashes[i].second;

#ifdef _WIN32
		strKey = ic.A2U8(strKey);
#endif

		bool bomit1 = false;
		bool bomit2 = false;

		if (ZFile::IsPathSuffix(strKey, ".lproj/locversion.plist")) {
			bomit1 = true;
			bomit2 = true;
		}

		if (ZFile::IsPathSuffix(strKey, ".DS_Store") || "Info.plist" == strKey || "PkgInfo" == strKey) {
			bomit2 = true;
		}

		if (!bomit1) {
			if (string::npos != strKey.rfind(".lproj/")) {
				jvFiles[strKey]["hash"] = "data:" + strSHA1Base64;
				jvFiles[strKey]["optional"] = true;
			} else {
				jvFiles[strKey] = "data:" + strSHA1Base64;
			}
		}

		if (!bomit2) {
			jvFiles2[strKey]["hash"] = "data:" + strSHA1Base64;
			jvFiles2[strKey]["hash2"] = "data:" + strSHA256Base64;
			if (string::npos != strKey.rfind(".lproj/")) {
				jvFiles2[strKey]["optional"] = true;
			}
		}
	}

	jvCodeRes["rules"]["^.*"] = true;
	jvCodeRes["rules"]["^.*\\.lproj/"]["optional"] = true;
	jvCodeRes["rules"]["^.*\\.lproj/"]["weight"] = 1000.0;
	jvCodeRes["rules"]["^.*\\.lproj/locversion.plist$"]["omit"] = true;
	jvCodeRes["rules"]["^.*\\.lproj/locversion.plist$"]["weight"] = 1100.0;
	jvCodeRes["rules"]["^Base\\.lproj/"]["weight"] = 1010.0;
	jvCodeRes["rules"]["^version.plist$"] = true;

	jvCodeRes["rules2"]["^.*"] = true;
	jvCodeRes["rules2"][".*\\.dSYM($|/)"]["weight"] = 11.0;
	jvCodeRes["rules2"]["^(.*/)?\\.DS_Store$"]["omit"] = true;
	jvCodeRes["rules2"]["^(.*/)?\\.DS_Store$"]["weight"] = 2000.0;
	jvCodeRes["rules2"]["^.*\\.lproj/"]["optional"] = true;
	jvCodeRes["rules2"]["^.*\\.lproj/"]["weight"] = 1000.0;
	jvCodeRes["rules2"]["^.*\\.lproj/locversion.plist$"]["omit"] = true;
	jvCodeRes["rules2"]["^.*\\.lproj/locversion.plist$"]["weight"] = 1100.0;
	jvCodeRes["rules2"]["^Base\\.lproj/"]["weight"] = 1010.0;
	jvCodeRes["rules2"]["^Info\\.plist$"]["omit"] = true;
	jvCodeRes["rules2"]["^Info\\.plist$"]["weight"] = 20.0;
	jvCodeRes["rules2"]["^PkgInfo$"]["omit"] = true;
	jvCodeRes["rules2"]["^PkgInfo$"]["weight"] = 20.0;
	jvCodeRes["rules2"]["^embedded\\.provisionprofile$"]["weight"] = 20.0;
	jvCodeRes["rules2"]["^version\\.plist$"]["weight"] = 20.0;

	return true;
}

void ZBundle::GetChangedFiles(jvalue& jvNode, vector<string>& arrChangedFiles)
{
	if (jvNode.has("files")) {
		for (size_t i = 0; i < jvNode["files"].size(); i++) {
			arrChangedFiles.push_back(jvNode["files"][i]);
		}
	}

	if (jvNode.has("folders")) {
		for (size_t i = 0; i < jvNode["folders"].size(); i++) {
			jvalue& jvSubNode = jvNode["folders"][i];
			GetChangedFiles(jvSubNode, arrChangedFiles);
			string strPath = jvSubNode["path"];
			arrChangedFiles.push_back(strPath + "/_CodeSignature/CodeResources");
			arrChangedFiles.push_back(strPath + "/" + jvSubNode["bundle_executable"].as_string());
		}
	}
}

void ZBundle::GetNodeChangedFiles(jvalue& jvNode, bool excludeProvisioning)
{
	if (jvNode.has("folders")) {
		for (size_t i = 0; i < jvNode["folders"].size(); i++) {
			GetNodeChangedFiles(jvNode["folders"][i], excludeProvisioning);
		}
	}

	vector<string> arrChangedFiles;
	GetChangedFiles(jvNode, arrChangedFiles);
	for (size_t i = 0; i < arrChangedFiles.size(); i++) {
		jvNode["changed"].push_back(arrChangedFiles[i]);
	}
	
	if (excludeProvisioning) {
		if ("/" == jvNode["path"]) { // root
			jvNode["changed"].push_back("embedded.mobileprovision");
		}
	}
}

bool ZBundle::SignFiles(jvalue& jvNode)
{
	if (!jvNode.has("files")) {
		return true;
	}

	// The executable of a bundle is signed with its bundle, below: signing it
	// here too would be done for nothing.
	set<string> setBundleExes;
	if ("/" == jvNode["path"]) {
		setBundleExes.insert(jvNode["bundle_executable"].as_string());
	} else {
		setBundleExes.insert(jvNode["path"].as_string() + "/" + jvNode["bundle_executable"].as_string());
	}
	if (jvNode.has("folders")) {
		for (size_t i = 0; i < jvNode["folders"].size(); i++) {
			jvalue& jvFolder = jvNode["folders"][i];
			setBundleExes.insert(jvFolder["path"].as_string() + "/" + jvFolder["bundle_executable"].as_string());
		}
	}

	vector<string> arrFiles;
	for (size_t i = 0; i < jvNode["files"].size(); i++) {
		string strFile = jvNode["files"][i];
		if (setBundleExes.count(strFile) == 0) {
			arrFiles.push_back(strFile);
		}
	}

#ifndef _WIN32
	// Two paths can lead to one file (Foo -> Versions/A/Foo): never sign it
	// from two threads. The last path wins, as when they were signed in turn.
	map<pair<dev_t, ino_t>, size_t> mapInodes;
	map<string, int64_t> mapSizes;
	for (size_t i = 0; i < arrFiles.size(); i++) {
		struct stat st = { 0 };
		if (0 == stat((m_strAppFolder + "/" + arrFiles[i]).c_str(), &st)) {
			mapSizes[arrFiles[i]] = (int64_t)st.st_size;
			auto inserted = mapInodes.insert(make_pair(make_pair(st.st_dev, st.st_ino), i));
			if (!inserted.second) {
				arrFiles[inserted.first->second].clear();
				inserted.first->second = i;
			}
		}
	}
	arrFiles.erase(remove(arrFiles.begin(), arrFiles.end(), string()), arrFiles.end());

	// The biggest first, see HashFiles.
	stable_sort(arrFiles.begin(), arrFiles.end(), [&](const string& a, const string& b) {
		return mapSizes[a] > mapSizes[b];
	});
#endif

	// Loose binaries do not depend on each other.
	ZParallel::For(arrFiles.size(), [&](size_t i) {
		const string& strFile = arrFiles[i];
		ZLog::PrintV(">>> SignFile: \t%s\n", strFile.c_str());
		string strPath = m_strAppFolder + "/" + strFile;
		const ZKnownFile* pKnown = m_known.Find(strPath);
		ZMachO macho;
		if (macho.Init(strPath.c_str())) {
			macho.SetKnown(pKnown);
			if (macho.Sign(m_pSignAsset, m_bForceSign, "", "", "", "") && NULL != pKnown) {
				KeepSignedHash(strPath, *pKnown);
			}
		} else {
			ZLog::WarnV(">>> Warning: Skipping non-Mach-O file: \t%s\n", strFile.c_str());
		}
	});
	return true;
}

bool ZBundle::SignFolders(jvalue& jvNode)
{
	if (!jvNode.has("folders")) {
		return true;
	}

	vector<jvalue*> arrFolders;
	for (size_t i = 0; i < jvNode["folders"].size(); i++) {
		arrFolders.push_back(&jvNode["folders"][i]);
	}

	auto depth = [](jvalue* pNode) {
		string strPath = (*pNode)["path"];
		return count(strPath.begin(), strPath.end(), '/');
	};

	// Deepest first (GetObjectsToSign sorted them): a bundle seals the ones it
	// contains. Two bundles at the same depth cannot contain each other.
	// With several assets the current one is a member: one bundle at a time.
	for (size_t uBegin = 0; uBegin < arrFolders.size();) {
		size_t uEnd = uBegin + 1;
		if (NULL == m_pSignAssets) {
			while (uEnd < arrFolders.size() && depth(arrFolders[uEnd]) == depth(arrFolders[uBegin])) {
				uEnd++;
			}
			// The biggest first, see HashFiles.
			map<jvalue*, int64_t> mapSizes;
			for (size_t i = uBegin; i < uEnd; i++) {
				jvalue& jvFolder = *arrFolders[i];
				mapSizes[&jvFolder] = ZFile::GetFileSizeV("%s/%s/%s", m_strAppFolder.c_str(), jvFolder["path"].as_cstr(), jvFolder["bundle_executable"].as_cstr());
			}
			stable_sort(arrFolders.begin() + uBegin, arrFolders.begin() + uEnd, [&](jvalue* a, jvalue* b) {
				return mapSizes[a] > mapSizes[b];
			});
		}
		atomic<bool> bSuccess(true);
		ZParallel::For(uEnd - uBegin, [&](size_t i) {
			if (bSuccess && !SignNode(*arrFolders[uBegin + i])) {
				bSuccess = false;
			}
		});
		if (!bSuccess) {
			return false;
		}
		uBegin = uEnd;
	}
	return true;
}

bool ZBundle::SignNode(jvalue& jvNode)
{
	if ("/" == jvNode["path"].as_string() && NULL == m_pSignAssets && m_bForceSign) {
		bool bSigned = false;
		jvalue jvRoot = jvNode; // signing writes to jvNode meanwhile
		ZParallel::For(2, [&](size_t i) {
			if (0 == i) {
				bSigned = SignFiles(jvNode) && SignFolders(jvNode);
			} else {
				HashUnchangedFiles(jvRoot);
			}
		});
		if (!bSigned) {
			return false;
		}
	} else if (!SignFiles(jvNode) || !SignFolders(jvNode)) {
		return false;
	}

	jbase64 b64;
	string strInfoSHA1;
	string strInfoSHA256;
	string strFolder = jvNode["path"];
	string strBundleId = jvNode["bundle_id"];
	string strBundleExe = jvNode["bundle_executable"];
	b64.decode(jvNode["sha1"].as_cstr(), strInfoSHA1);
	b64.decode(jvNode["sha256"].as_cstr(), strInfoSHA256);
	if (strBundleId.empty() || strBundleExe.empty() || strInfoSHA1.empty() ||
		strInfoSHA256.empty()) {
		ZLog::ErrorV(">>> Can't get BundleID or BundleExecute or Info.plist SHASum in Info.plist! %s\n", strFolder.c_str());
		return false;
	}

#ifdef _WIN32
	iconv ic;
	strBundleExe = ic.U82A(strBundleExe);
#endif

	string strBaseFolder = m_strAppFolder;
	if ("/" != strFolder) {
		strBaseFolder += "/";
		strBaseFolder += strFolder;
	}

	string strExePath = strBaseFolder + "/" + strBundleExe;
	ZLog::PrintV(">>> SignFolder: %s, (%s)\n", ("/" == strFolder) ? ZUtil::GetBaseName(m_strAppFolder.c_str()) : strFolder.c_str(), strBundleExe.c_str());

	const ZKnownFile* pKnown = m_known.Find(strExePath);
	ZMachO macho;
	macho.SetKnown(pKnown);
	if (!macho.Init(strExePath.c_str())) {
		ZLog::ErrorV(">>> Can't parse BundleExecute file! %s\n", strExePath.c_str());
#if !TARGET_OS_IOS
		return false;
#else
		return true;
#endif
	}

	bool bForceSign = m_bForceSign;
	if ("/" == strFolder) { // inject/remove dylib before CodeResources generation
		for (const string& strDylibFile : m_arrInjectDylibs) {
			if (macho.InjectDylib(m_bWeakInject, strDylibFile.c_str())) {
				bForceSign = true;
			}
		}
		if (!m_setRemoveDylibs.empty()) {
			macho.RemoveDylibs(m_setRemoveDylibs);
			for (const string& name : m_setRemoveDylibs) {
				string baseName = name;
				if (baseName.find("@executable_path/") == 0) {
					baseName = baseName.substr(17);
				}
				ZFile::RemoveFileV("%s/%s", m_strAppFolder.c_str(), baseName.c_str());
			}
			bForceSign = true;
		}
	}

	ZFile::CreateFolderV("%s/_CodeSignature", strBaseFolder.c_str());
	string strCodeResFile = strBaseFolder + "/_CodeSignature/CodeResources";

	jvalue jvCodeRes;
	if (!bForceSign) {
		jvCodeRes.read_plist_from_file(strCodeResFile.c_str());
	}

	if (bForceSign || jvCodeRes.is_null()) { // create
		if (!GenerateCodeResources(strBaseFolder, jvCodeRes)) {
			ZLog::ErrorV(">>> Create CodeResources failed! %s\n", strBaseFolder.c_str());
			return false;
		}
	} else if (jvNode.has("changed")) { // use existsed
		for (size_t i = 0; i < jvNode["changed"].size(); i++) {
			string strFile = jvNode["changed"][i].as_cstr();
			string strRealFile = m_strAppFolder + "/" + strFile;

			string strFileSHA1;
			string strFileSHA256;
			if (!ZSHA::SHABase64File(strRealFile.c_str(), strFileSHA1, strFileSHA256)) {
				ZLog::ErrorV(">>> Can't get changed file SHASum! %s", strFile.c_str());
				return false;
			}

			string strKey = strFile;
			if ("/" != strFolder) {
				strKey = strFile.substr(strFolder.size() + 1);
			}

			jvCodeRes["files"][strKey] = "data:" + strFileSHA1;
			jvCodeRes["files2"][strKey]["hash"] = "data:" + strFileSHA1;
			jvCodeRes["files2"][strKey]["hash2"] = "data:" + strFileSHA256;

			ZLog::DebugV("\t\tChanged file: %s, %s\n", strFileSHA1.c_str(), strKey.c_str());
		}
	}

	string strCodeResData;
	jvCodeRes.style_write_plist(strCodeResData);
	if (!ZFile::WriteFile(strCodeResFile.c_str(), strCodeResData)) {
		ZLog::ErrorV("\tWriting CodeResources failed! %s\n", strCodeResFile.c_str());
		return false;
	}

	if (m_pSignAssets) {
		auto endsWith = [](const string& str, const string& suffix) {
			return str.size() >= suffix.size() && 0 == str.compare(str.size()-suffix.size(), suffix.size(), suffix);
		};

		for (auto it = m_pSignAssets->rbegin(); it != m_pSignAssets->rend(); ++it) {
			m_pSignAsset = &(*it);
			if (endsWith(m_pSignAsset->m_strApplicationId, strBundleId)) {
				if (!ZFile::WriteFileV(m_pSignAsset->m_strProvData, "%s/%s/embedded.mobileprovision", m_strAppFolder.c_str(), strFolder.c_str())) {
					ZLog::ErrorV(">>> Can't write embedded.mobileprovision!\n");
					return false;
				}
				break;
			}
		}
	}

	if (!macho.Sign(m_pSignAsset, bForceSign, strBundleId, strInfoSHA1, strInfoSHA256, strCodeResData)) {
		return false;
	}

	// The bundle around this one lists its executable: hashed now, while other
	// bundles are still being signed.
	if ("/" != strFolder && NULL == m_pSignAssets && m_bForceSign) {
		string strSHA1, strSHA256;
		if (NULL != pKnown) {
			KeepSignedHash(strExePath, *pKnown);
		}
		HashFile(strExePath, true, strSHA1, strSHA256);
	}

	return true;
}

bool ZBundle::ModifyPluginsBundleId(const string& strOldBundleId, const string& strNewBundleId)
{
	vector<string> arrFolders;
	ZFile::EnumFolder(m_strAppFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		if (bFolder) {
			if (ZFile::IsPathSuffix(strPath, ".app") || ZFile::IsPathSuffix(strPath, ".appex")) {
				arrFolders.push_back(strPath);
			}
		}
		return false;
	});

	for (const string& strFolder: arrFolders) {
		jvalue jvInfo;
		if (!jvInfo.read_plist_from_file("%s/Info.plist", strFolder.c_str())) {
			ZLog::WarnV(">>> Can't find Plugin's Info.plist! %s\n", strFolder.c_str());
			continue;
		}

		string strOldPIBundleID = jvInfo["CFBundleIdentifier"];
		string strNewPIBundleID = strOldPIBundleID;
		ZUtil::StringReplace(strNewPIBundleID, strOldBundleId, strNewBundleId);
		jvInfo["CFBundleIdentifier"] = strNewPIBundleID;
		ZLog::PrintV(">>> BundleId: \t%s -> %s, Plugin\n", strOldPIBundleID.c_str(), strNewPIBundleID.c_str());

		if (jvInfo.has("WKCompanionAppBundleIdentifier")) {
			string strOldWKCBundleID = jvInfo["WKCompanionAppBundleIdentifier"];
			string strNewWKCBundleID = strOldWKCBundleID;
			ZUtil::StringReplace(strNewWKCBundleID, strOldBundleId, strNewBundleId);
			jvInfo["WKCompanionAppBundleIdentifier"] = strNewWKCBundleID;
			ZLog::PrintV(">>> BundleId: \t%s -> %s, Plugin-WKCompanionAppBundleIdentifier\n", strOldWKCBundleID.c_str(), strNewWKCBundleID.c_str());
		}

		if (jvInfo.has("NSExtension")) {
			if (jvInfo["NSExtension"].has("NSExtensionAttributes")) {
				if (jvInfo["NSExtension"]["NSExtensionAttributes"].has("WKAppBundleIdentifier")) {
					string strOldWKBundleID = jvInfo["NSExtension"]["NSExtensionAttributes"]["WKAppBundleIdentifier"];
					string strNewWKBundleID = strOldWKBundleID;
					ZUtil::StringReplace(strNewWKBundleID, strOldBundleId, strNewBundleId);
					jvInfo["NSExtension"]["NSExtensionAttributes"]["WKAppBundleIdentifier"] = strNewWKBundleID;
					ZLog::PrintV(">>> BundleId: \t%s -> %s, NSExtension-NSExtensionAttributes-WKAppBundleIdentifier\n", strOldWKBundleID.c_str(), strNewWKBundleID.c_str());
				}
			}
		}

		jvInfo.style_write_plist_to_file("%s/Info.plist", strFolder.c_str());
	}

	return true;
}

bool ZBundle::ModifyBundleInfo(const string& strBundleId, const string& strBundleVersion, const string& strDisplayName)
{
	jvalue jvInfo;
	if (!jvInfo.read_plist_from_file("%s/Info.plist", m_strAppFolder.c_str())) {
		ZLog::ErrorV(">>> Can't find app's Info.plist! %s\n", m_strAppFolder.c_str());
		return false;
	}

	if (!strBundleId.empty()) {
		string strOldBundleId = jvInfo["CFBundleIdentifier"];
		jvInfo["CFBundleIdentifier"] = strBundleId;
		ZLog::PrintV(">>> BundleId: \t%s -> %s\n", strOldBundleId.c_str(), strBundleId.c_str());
		ModifyPluginsBundleId(strOldBundleId, strBundleId);
	}

	if (!strDisplayName.empty()) {

		string strNewDisplayName = strDisplayName;

#ifdef _WIN32
		iconv ic;
		strNewDisplayName = ic.A2U8(strDisplayName);
#endif

		string strOldDisplayName = jvInfo["CFBundleDisplayName"];
		if (strOldDisplayName.empty()) {
			strOldDisplayName = jvInfo["CFBundleName"].as_cstr();
		}

		jvInfo["CFBundleName"] = strNewDisplayName;
		jvInfo["CFBundleDisplayName"] = strNewDisplayName;

		jvalue jvInfoStrings;
		if (jvInfoStrings.read_plist_from_file("%s/zh_CN.lproj/InfoPlist.strings", m_strAppFolder.c_str())) {
			jvInfoStrings["CFBundleName"] = strNewDisplayName;
			jvInfoStrings["CFBundleDisplayName"] = strNewDisplayName;
			jvInfoStrings.style_write_plist_to_file("%s/zh_CN.lproj/InfoPlist.strings", m_strAppFolder.c_str());
		}

		jvInfoStrings.clear();
		if (jvInfoStrings.read_plist_from_file("%s/zh-Hans.lproj/InfoPlist.strings", m_strAppFolder.c_str())) {
			jvInfoStrings["CFBundleName"] = strNewDisplayName;
			jvInfoStrings["CFBundleDisplayName"] = strNewDisplayName;
			jvInfoStrings.style_write_plist_to_file("%s/zh-Hans.lproj/InfoPlist.strings", m_strAppFolder.c_str());
		}

#ifdef _WIN32
		strOldDisplayName = ic.U82A(strOldDisplayName);
		strNewDisplayName = ic.U82A(strNewDisplayName);
#endif

		ZLog::PrintV(">>> BundleName: %s -> %s\n", strOldDisplayName.c_str(), strNewDisplayName.c_str());
	}

	if (!strBundleVersion.empty()) {
		string strOldBundleVersion = jvInfo["CFBundleVersion"];
		jvInfo["CFBundleVersion"] = strBundleVersion;
		jvInfo["CFBundleShortVersionString"] = strBundleVersion;
		ZLog::PrintV(">>> BundleVersion: %s -> %s\n", strOldBundleVersion.c_str(), strBundleVersion.c_str());
	}

	jvInfo.style_write_plist_to_file("%s/Info.plist", m_strAppFolder.c_str());
	return true;
}

void ZBundle::ApplyAppModifications()
{

	if (m_bEnableDocuments) {
		jvalue jvInfo;
		jvInfo.read_plist_from_file("%s/Info.plist", m_strAppFolder.c_str());
		jvInfo["UISupportsDocumentBrowser"] = true;
		jvInfo["UIFileSharingEnabled"] = true;
		jvInfo.style_write_plist_to_file("%s/Info.plist", m_strAppFolder.c_str());
		m_bForceSign = true;
		ZLog::Print(">>> Enabled documents support\n");
	}

	if (!m_strMinVersion.empty()) {
		jvalue jvInfo;
		jvInfo.read_plist_from_file("%s/Info.plist", m_strAppFolder.c_str());
		string strOldVersion = jvInfo["MinimumOSVersion"];
		jvInfo["MinimumOSVersion"] = m_strMinVersion;
		jvInfo.style_write_plist_to_file("%s/Info.plist", m_strAppFolder.c_str());
		m_bForceSign = true;
		ZLog::PrintV(">>> MinimumOSVersion: %s -> %s\n", strOldVersion.c_str(), m_strMinVersion.c_str());
	}

	if (m_bRemoveExtensions) {
		const char* extDirs[] = {"PlugIns", "Extensions"};
		for (const char* dir : extDirs) {
			string strPath = m_strAppFolder + "/" + dir;
			if (ZFile::IsFolder(strPath.c_str())) {
				ZFile::RemoveFolder(strPath.c_str());
				ZLog::PrintV(">>> Removed %s\n", dir);
				m_bForceSign = true;
			}
		}
	}

	if (m_bRemoveWatchApp) {
		const char* watchDirs[] = {"Watch", "WatchKit", "com.apple.WatchPlaceholder"};
		for (const char* dir : watchDirs) {
			string strPath = m_strAppFolder + "/" + dir;
			if (ZFile::IsFolder(strPath.c_str())) {
				ZFile::RemoveFolder(strPath.c_str());
				ZLog::PrintV(">>> Removed %s\n", dir);
				m_bForceSign = true;
			}
		}
	}

	if (m_bRemoveUISupportedDevices) {
		jvalue jvInfo;
		jvInfo.read_plist_from_file("%s/Info.plist", m_strAppFolder.c_str());
		if (jvInfo.has("UISupportedDevices")) {
			jvInfo.erase("UISupportedDevices");
			jvInfo.style_write_plist_to_file("%s/Info.plist", m_strAppFolder.c_str());
			m_bForceSign = true;
			ZLog::Print(">>> Removed UISupportedDevices\n");
		}
	}
}

bool ZBundle::SignFolder(ZSignAsset* pSignAsset,
							const string& strFolder,
							const string& strBundleId,
							const string& strBundleVersion,
							const string& strDisplayName,
							const vector<string>& arrInjectDylibs,
							const vector<string>& arrRemoveDylibNames,
							bool bForce,
							bool bWeakInject,
							bool bEnableCache,
							bool bRemoveProvision)
{
	m_bForceSign = bForce;
	m_pSignAsset = pSignAsset;
	m_bWeakInject = bWeakInject;
	m_bRemoveProvision = bRemoveProvision;
	m_setRemoveDylibs.clear();
	for (const string& name : arrRemoveDylibNames) {
		if (name.find('/') != string::npos) {
			m_setRemoveDylibs.insert(name);
		} else {
			m_setRemoveDylibs.insert("@executable_path/" + name);
		}
	}
	m_mapHashes.clear();
	if (NULL == m_pSignAsset) {
		return false;
	}

	if (!FindAppFolder(strFolder, m_strAppFolder)) {
		ZLog::ErrorV(">>> Can't find app folder! %s\n", strFolder.c_str());
		return false;
	}

	// With several profiles, the files of a bundle change after its listing.
	if (NULL == m_pSignAssets) {
		m_known.Load(m_strHashesFile, m_strAppFolder);
	}

	ApplyAppModifications();

	if (!strBundleId.empty() || !strDisplayName.empty() || !strBundleVersion.empty()) {
		m_bForceSign = true;
		if (!ModifyBundleInfo(strBundleId, strBundleVersion, strDisplayName)) {
			return false;
		}
	}

	// iOS reads SHA-256 code directories since iOS 11. As Apple's codesign does,
	// the SHA-1 one is only made for apps that open on an older version.
	jvalue jvMain;
	jvMain.read_plist_from_file("%s/Info.plist", m_strAppFolder.c_str());
	if (jvMain.has("MinimumOSVersion") && atoi(jvMain["MinimumOSVersion"].as_cstr()) >= 11) {
		pSignAsset->m_bSHA256Only = true;
		if (m_pSignAssets) {
			for (ZSignAsset& asset : *m_pSignAssets) {
				asset.m_bSHA256Only = true;
			}
		}
	}

	ZFile::RemoveFileV("%s/embedded.mobileprovision", m_strAppFolder.c_str());
	if (!pSignAsset->m_strProvData.empty()) {
		if (bRemoveProvision) {
			if (!ZFile::WriteFileV(pSignAsset->m_strProvData, "%s/embedded.mobileprovision", m_strAppFolder.c_str())) { // embedded.mobileprovision
				ZLog::ErrorV(">>> Can't write embedded.mobileprovision!\n");
				return false;
			}
		}
	}

	if (!arrInjectDylibs.empty()) {
		m_bForceSign = true;
		for (const string& strDylibFile : arrInjectDylibs) {
			string strFileName = ZUtil::GetBaseName(strDylibFile.c_str());
			if (ZFile::CopyFileV(strDylibFile.c_str(), "%s/%s", m_strAppFolder.c_str(), strFileName.c_str())) {
				m_arrInjectDylibs.push_back("@executable_path/" + strFileName);
			}
		}
	}

	string strCacheName;
	ZSHA::SHA1Text(m_strAppFolder, strCacheName);
	if (!ZFile::IsFileExistsV("./.zsign_cache/%s.json", strCacheName.c_str())) {
		m_bForceSign = true;
	}

	jvalue jvRoot;
	if (m_bForceSign) {
		jvRoot["path"] = "/";
		jvRoot["root"] = m_strAppFolder;
		if (!GetSignFolderInfo(m_strAppFolder, jvRoot, true)) {
			ZLog::ErrorV(">>> Can't get BundleID, BundleVersion, or BundleExecute in Info.plist! %s\n", m_strAppFolder.c_str());
			return false;
		}
		if (!GetObjectsToSign(m_strAppFolder, jvRoot)) {
			return false;
		}
		GetNodeChangedFiles(jvRoot, bRemoveProvision);
	} else {
		jvRoot.read_from_file("./.zsign_cache/%s.json", strCacheName.c_str());
	}

	string strAppName = jvRoot["name"];

#ifdef _WIN32
	iconv ic;
	strAppName = ic.U82A(strAppName);
#endif

	ZLog::PrintV(">>> Signing: \t%s ...\n", m_strAppFolder.c_str());
	ZLog::PrintV(">>> AppName: \t%s\n", strAppName.c_str());
	ZLog::PrintV(">>> BundleId: \t%s\n", jvRoot["bundle_id"].as_cstr());
	ZLog::PrintV(">>> Version: \t%s\n", jvRoot["bundle_version"].as_cstr());
	ZLog::PrintV(">>> TeamId: \t%s\n", m_pSignAsset->m_strTeamId.c_str());
	ZLog::PrintV(">>> SubjectCN: \t%s\n", m_pSignAsset->m_strSubjectCN.c_str());
	ZLog::PrintV(">>> ReadCache: \t%s\n", m_bForceSign ? "NO" : "YES");
	ZLog::PrintV(">>> Exclude MobileProvision: \t%s\n", bRemoveProvision ? "NO" : "YES");

	if (SignNode(jvRoot)) {
		if (bEnableCache) {
			ZFile::CreateFolder("./.zsign_cache");
			jvRoot.style_write_to_file("./.zsign_cache/%s.json", strCacheName.c_str());
		}
		return true;
	}

	return false;
}

bool ZBundle::SignFolder(list<ZSignAsset>* pSignAssets,
						const string& strFolder,
						const string& strBundleId,
						const string& strBundleVersion,
						const string& strDisplayName,
						const vector<string>& arrInjectDylibs,
						const vector<string>& arrRemoveDylibNames,
						bool bForce,
						bool bWeakInject,
						bool bEnableCache,
						bool bRemoveProvision)
{
	m_pSignAssets = pSignAssets;
	return SignFolder(&m_pSignAssets->front(), strFolder, strBundleId, strBundleVersion, strDisplayName, arrInjectDylibs, arrRemoveDylibNames, bForce, bWeakInject, bEnableCache, bRemoveProvision);
}
