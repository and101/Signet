#include "bundle.h"
#include "base64.h"
#include "common.h"
#include "macho.h"
#include "sys/stat.h"
#include "sys/types.h"
#include <atomic>

// PATCH(signet): helpers for hashing resource files on several threads and caching their digests.
namespace {

bool IsMachOMagic(uint32_t magic)
{
	switch (magic) {
	case 0xfeedface: case 0xcefaedfe: case 0xfeedfacf: case 0xcffaedfe: // thin
	case 0xcafebabe: case 0xbebafeca: case 0xcafebabf: case 0xbfbafeca: // fat
		return true;
	default:
		return false;
	}
}

// zsign rewrites these while signing, so their digests are never kept.
bool IsSigningOutput(const string& strRelPath)
{
	// Not ZUtil::GetBaseName: basename() may use a static buffer, and this runs on several threads.
	size_t uSlash = strRelPath.rfind('/');
	string strName = (string::npos == uSlash) ? strRelPath : strRelPath.substr(uSlash + 1);
	if ("embedded.mobileprovision" == strName) {
		return true;
	}
	return "CodeResources" == strName &&
		   (strRelPath == "_CodeSignature/CodeResources" || ZFile::IsPathSuffix(strRelPath, "/_CodeSignature/CodeResources"));
}

// Size and modification time of a regular file (links aren't followed); false for anything else.
bool StatRegularFile(const string& strPath, int64_t& size, int64_t& sec, int64_t& nsec)
{
	struct stat st = { 0 };
	if (0 != lstat(strPath.c_str(), &st) || !S_ISREG(st.st_mode)) {
		return false;
	}
	size = (int64_t)st.st_size;
#ifdef __APPLE__
	sec = (int64_t)st.st_mtimespec.tv_sec;
	nsec = (int64_t)st.st_mtimespec.tv_nsec;
#else
	sec = (int64_t)st.st_mtim.tv_sec;
	nsec = (int64_t)st.st_mtim.tv_nsec;
#endif
	return true;
}

// A file name as the folder spells it. An accented name can be written in two ways that the file system treats as one,
// but names are compared by their bytes here, and Info.plist may use the other one.
string NameOnDisk(const string& strFolder, const string& strName)
{
#ifndef _WIN32
	bool bASCII = std::all_of(strName.begin(), strName.end(), [](char c) { return (unsigned char)c < 0x80; });
	struct stat st = { 0 };
	if (bASCII || string::npos != strName.find('/') || 0 != lstat((strFolder + "/" + strName).c_str(), &st)) {
		return strName;
	}
	DIR* dir = opendir(strFolder.c_str());
	if (NULL == dir) {
		return strName;
	}
	string strFound = strName;
	while (struct dirent* entry = readdir(dir)) {
		if (strName == entry->d_name) {
			strFound = strName;
			break;
		}
		if (entry->d_ino == st.st_ino) {
			strFound = entry->d_name;
		}
	}
	closedir(dir);
	return strFound;
#else
	return strName;
#endif
}

const char* kDigestCacheHeader = "zsign-digests 2"; // 1 could hold digests of injected files

std::atomic<uint64_t> g_prehashTicket(0);
std::mutex g_prehashMutex; // held while a prehash's cache is put in place, so a cancelled one never is

} // namespace

bool ZBundle::HashFiles(const string& strAppFolder, const vector<string>& arrRelPaths, map<string, FileDigest>& mapDigests,
						vector<pair<string, string>>& arrResults, const std::function<bool()>& fnCancelled, bool* pChanged)
{
	struct Slot {
		bool bOK = false;
		bool bCacheable = false;
		FileDigest digest;
	};
	vector<Slot> arrSlots(arrRelPaths.size());
	// mapDigests is only read while the workers run, and only updated after they finish.
	ZUtil::ParallelFor(arrRelPaths.size(), [&](size_t i) {
		if (fnCancelled && fnCancelled()) {
			return;
		}
		const string& strRel = arrRelPaths[i];
		string strPath = strAppFolder + "/" + strRel;
		Slot& slot = arrSlots[i];
		int64_t size = 0, sec = 0, nsec = 0;
		bool bRegular = StatRegularFile(strPath, size, sec, nsec);
		if (bRegular) {
			auto it = mapDigests.find(strRel);
			if (it != mapDigests.end() && it->second.size == size && it->second.mtimeSec == sec && it->second.mtimeNsec == nsec) {
				slot.digest = it->second;
				slot.bOK = true;
				return;
			}
		}
		uint32_t magic = 0;
		if (!ZSHA::SHABase64FileStream(strPath.c_str(), slot.digest.sha1, slot.digest.sha256, &magic, fnCancelled)) {
			return;
		}
		slot.bOK = true;
		int64_t size2 = 0, sec2 = 0, nsec2 = 0;
		// Kept only if the file didn't change while it was read.
		slot.bCacheable = bRegular && !IsMachOMagic(magic) && !IsSigningOutput(strRel) &&
						  StatRegularFile(strPath, size2, sec2, nsec2) && size2 == size && sec2 == sec && nsec2 == nsec;
		slot.digest.size = size;
		slot.digest.mtimeSec = sec;
		slot.digest.mtimeNsec = nsec;
	});

	bool bAllOK = true;
	arrResults.clear();
	arrResults.reserve(arrSlots.size());
	for (size_t i = 0; i < arrSlots.size(); i++) {
		Slot& slot = arrSlots[i];
		bAllOK = bAllOK && slot.bOK;
		if (slot.bCacheable) {
			mapDigests[arrRelPaths[i]] = slot.digest;
			if (NULL != pChanged) {
				*pChanged = true;
			}
		}
		arrResults.push_back(make_pair(slot.digest.sha1, slot.digest.sha256));
	}
	return bAllOK;
}

void ZBundle::LoadDigests(const string& strPath, map<string, FileDigest>& mapDigests)
{
	struct stat st = { 0 };
	if (0 != stat(strPath.c_str(), &st) || !S_ISREG(st.st_mode) || st.st_size > 256 * 1024 * 1024) {
		return;
	}
	string strData;
	if (!ZFile::ReadFile(strPath.c_str(), strData)) {
		return;
	}
	size_t pos = strData.find('\n');
	if (string::npos == pos || strData.compare(0, pos, kDigestCacheHeader) != 0) {
		return; // another format: hash everything
	}
	pos++;
	while (pos < strData.size()) {
		size_t end = strData.find('\n', pos);
		if (string::npos == end) {
			break; // a cut-off last line
		}
		string strLine = strData.substr(pos, end - pos);
		pos = end + 1;
		// size, seconds, nanoseconds, SHA-1, SHA-256 (base64), then the path, which may contain tabs.
		size_t fields[5];
		size_t start = 0;
		bool bValid = true;
		for (int f = 0; f < 5; f++) {
			fields[f] = strLine.find('\t', start);
			if (string::npos == fields[f]) {
				bValid = false;
				break;
			}
			start = fields[f] + 1;
		}
		if (!bValid || start >= strLine.size()) {
			continue;
		}
		auto number = [&](size_t from, size_t to, int64_t& value) {
			string strNumber = strLine.substr(from, to - from);
			if (strNumber.empty() || strNumber.size() > 20) {
				return false;
			}
			char* pEnd = NULL;
			errno = 0;
			long long n = strtoll(strNumber.c_str(), &pEnd, 10);
			if (0 != errno || NULL == pEnd || '\0' != *pEnd || n < 0) {
				return false;
			}
			value = (int64_t)n;
			return true;
		};
		FileDigest digest;
		if (!number(0, fields[0], digest.size) || !number(fields[0] + 1, fields[1], digest.mtimeSec) ||
			!number(fields[1] + 1, fields[2], digest.mtimeNsec)) {
			continue;
		}
		digest.sha1 = strLine.substr(fields[2] + 1, fields[3] - fields[2] - 1);
		digest.sha256 = strLine.substr(fields[3] + 1, fields[4] - fields[3] - 1);
		if (digest.sha1.size() != 28 || digest.sha256.size() != 44) {
			continue;
		}
		string strRel = strLine.substr(fields[4] + 1);
		if (IsSigningOutput(strRel)) {
			continue;
		}
		mapDigests[strRel] = digest;
	}
}

bool ZBundle::SaveDigests(const string& strPath, const map<string, FileDigest>& mapDigests, const uint64_t* pTicket)
{
	string strData = kDigestCacheHeader;
	strData += "\n";
	for (const auto& entry : mapDigests) {
		if (string::npos != entry.first.find('\n')) {
			continue;
		}
		strData += std::to_string(entry.second.size) + "\t" + std::to_string(entry.second.mtimeSec) + "\t" +
				   std::to_string(entry.second.mtimeNsec) + "\t" + entry.second.sha1 + "\t" + entry.second.sha256 + "\t" +
				   entry.first + "\n";
	}
#ifdef _WIN32
	return ZFile::WriteFile(strPath.c_str(), strData);
#else
	// Written aside and renamed into place, so a reader never sees half a file.
	string strTemp = strPath + ".XXXXXX";
	int fd = mkstemp(&strTemp[0]);
	if (fd < 0) {
		return false;
	}
	size_t written = 0;
	while (written < strData.size()) {
		ssize_t n = write(fd, strData.data() + written, strData.size() - written);
		if (n < 0 && EINTR == errno) {
			continue;
		}
		if (n <= 0) {
			break;
		}
		written += (size_t)n;
	}
	bool bOK = (0 == close(fd)) && written == strData.size();
	if (bOK) {
		std::unique_lock<std::mutex> lock(g_prehashMutex, std::defer_lock);
		if (NULL != pTicket) {
			lock.lock();
		}
		bOK = (NULL == pTicket || *pTicket == g_prehashTicket.load()) && 0 == rename(strTemp.c_str(), strPath.c_str());
	}
	if (!bOK) {
		unlink(strTemp.c_str());
	}
	return bOK;
#endif
}

uint64_t ZBundle::PrehashTicket()
{
	return g_prehashTicket.load();
}

void ZBundle::CancelPrehash()
{
	std::lock_guard<std::mutex> lock(g_prehashMutex);
	g_prehashTicket++;
}

bool ZBundle::PrehashFolder(const string& strAppFolder, const string& strCachePath, uint64_t uTicket)
{
	auto fnCancelled = [uTicket]() { return g_prehashTicket.load() != uTicket; };
	map<string, FileDigest> mapDigests;
	LoadDigests(strCachePath, mapDigests);
	vector<string> arrCandidates;
	ZFile::EnumFolder(strAppFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		if (!bFolder) {
			arrCandidates.push_back(strPath.substr(strAppFolder.size() + 1));
		}
		return false;
	});
	// Only regular files that aren't Mach-O: signing changes binaries, so hashing them now would be wasted.
	vector<char> arrKeep(arrCandidates.size(), 0);
	ZUtil::ParallelFor(arrCandidates.size(), [&](size_t i) {
		if (fnCancelled()) {
			return;
		}
		const string& strRel = arrCandidates[i];
		string strPath = strAppFolder + "/" + strRel;
		int64_t size = 0, sec = 0, nsec = 0;
		if (IsSigningOutput(strRel) || !StatRegularFile(strPath, size, sec, nsec)) {
			return;
		}
		uint32_t magic = 0;
		int fd = open(strPath.c_str(), O_RDONLY);
		if (fd < 0) {
			return;
		}
		ssize_t n = read(fd, &magic, sizeof(magic));
		close(fd);
		arrKeep[i] = (n != (ssize_t)sizeof(magic) || !IsMachOMagic(magic)) ? 1 : 0;
	});
	vector<string> arrRelPaths;
	for (size_t i = 0; i < arrCandidates.size(); i++) {
		if (arrKeep[i]) {
			arrRelPaths.push_back(arrCandidates[i]);
		}
	}
	vector<pair<string, string>> arrResults;
	bool bChanged = false;
	bool bComplete = HashFiles(strAppFolder, arrRelPaths, mapDigests, arrResults, fnCancelled, &bChanged);
	if (fnCancelled()) {
		return false;
	}
	return (!bChanged || SaveDigests(strCachePath, mapDigests, &uTicket)) && bComplete;
}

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
	jvNode["bundle_executable"] = NameOnDisk(strFolder, strBundleExe); // PATCH(signet)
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

bool ZBundle::GetObjectsToSign(const string& strFolder, jvalue& jvInfo)
{
	// PATCH(signet): the app is walked once, not once for bundles and again for files. Files whose digests are cached
	// aren't Mach-O (those are never cached); the rest have their first bytes read on several threads.
	vector<string> allBundles;
	vector<string> arrFiles;
	ZFile::EnumFolder(strFolder.c_str(), true, NULL, [&](bool bFolder, const string& strPath) {
		if (bFolder) {
			if (ZFile::IsPathSuffix(strPath, ".app") ||
				ZFile::IsPathSuffix(strPath, ".appex") ||
				ZFile::IsPathSuffix(strPath, ".framework") ||
				ZFile::IsPathSuffix(strPath, ".xctest")) {
				allBundles.push_back(strPath);
			}
		} else if (string::npos == strPath.find(".dSYM") && string::npos == strPath.find("_WatchKitStub")) {
			arrFiles.push_back(strPath);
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
	
	vector<char> arrMachO(arrFiles.size(), 0);
	ZUtil::ParallelFor(arrFiles.size(), [&](size_t i) {
		const string& strPath = arrFiles[i];
		int64_t size = 0, sec = 0, nsec = 0;
		auto it = m_mapDigests.find(strPath.substr(m_strAppFolder.size() + 1));
		if (it != m_mapDigests.end() && StatRegularFile(strPath, size, sec, nsec) &&
			it->second.size == size && it->second.mtimeSec == sec && it->second.mtimeNsec == nsec) {
			return;
		}
		FILE* fp = NULL;
#ifdef _WIN32
		fopen_s(&fp, strPath.c_str(), "rb");
#else
		fp = fopen(strPath.c_str(), "rb");
#endif
		if (fp) {
			setvbuf(fp, NULL, _IONBF, 0); // only four bytes are needed, not a buffer full
			uint32_t magic = 0;
			if (1 == fread(&magic, sizeof(magic), 1, fp)) {
				arrMachO[i] = (magic == MH_MAGIC || magic == MH_CIGAM ||
							   magic == MH_MAGIC_64 || magic == MH_CIGAM_64 ||
							   magic == FAT_MAGIC || magic == FAT_CIGAM) ? 1 : 0;
			}
			fclose(fp);
		}
	});
	for (size_t i = 0; i < arrFiles.size(); i++) {
		if (arrMachO[i]) {
			jvInfo["files"].push_back(arrFiles[i].substr(m_strAppFolder.size() + 1));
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
	setFiles.erase(NameOnDisk(strFolder, strBundleExe)); // PATCH(signet): or the executable seals itself
	
	jvCodeRes.clear();
	jvCodeRes["files"] = jvalue(jvalue::E_OBJECT);
	jvCodeRes["files2"] = jvalue(jvalue::E_OBJECT);

	vector<string> arrKeys;
	for (const string& strKey : setFiles) {
		if (m_bRemoveProvision && strKey == "embedded.mobileprovision") {
			string strProvFile = strFolder + "/embedded.mobileprovision";
			remove(strProvFile.c_str());
			ZLog::Print(">>> Removed embedded.mobileprovision\n");
			continue;
		}
		arrKeys.push_back(strKey);
	}

	// PATCH(signet): files are hashed on several threads, each once per signing (or not at all if the digest cache
	// still matches them), instead of one by one for every bundle they're in. The plist is still built in order.
	// A file that can't be read now fails signing; it used to get the digest of an empty file.
	string strPrefix;
	if (strFolder.size() > m_strAppFolder.size()) {
		strPrefix = strFolder.substr(m_strAppFolder.size() + 1) + "/";
	}
	vector<string> arrRelPaths;
	arrRelPaths.reserve(arrKeys.size());
	for (const string& strKey : arrKeys) {
		arrRelPaths.push_back(strPrefix + strKey);
	}
	vector<pair<string, string>> arrDigests;
	if (!HashFiles(m_strAppFolder, arrRelPaths, m_mapDigests, arrDigests)) {
		ZLog::ErrorV(">>> Can't hash the files in %s\n", strFolder.c_str());
		return false;
	}

	for (size_t uIndex = 0; uIndex < arrKeys.size(); uIndex++) {
		string strKey = arrKeys[uIndex];
		const string& strSHA1Base64 = arrDigests[uIndex].first;
		const string& strSHA256Base64 = arrDigests[uIndex].second;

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
				jvCodeRes["files"][strKey]["hash"] = "data:" + strSHA1Base64;
				jvCodeRes["files"][strKey]["optional"] = true;
			} else {
				jvCodeRes["files"][strKey] = "data:" + strSHA1Base64;
			}
		}

		if (!bomit2) {
			jvCodeRes["files2"][strKey]["hash"] = "data:" + strSHA1Base64;
			jvCodeRes["files2"][strKey]["hash2"] = "data:" + strSHA256Base64;
			if (string::npos != strKey.rfind(".lproj/")) {
				jvCodeRes["files2"][strKey]["optional"] = true;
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

bool ZBundle::SignNode(jvalue& jvNode)
{
	if (jvNode.has("files")) {
		// PATCH(signet): the bundle's own executable is signed below with its bundle ID; signing it here first,
		// without one, fails for wildcard profiles.
		string strNodePath = jvNode["path"];
		string strNodeExe = jvNode["bundle_executable"];
		string strOwnExe = ("/" == strNodePath) ? strNodeExe : strNodePath + "/" + strNodeExe;
		// PATCH(signet): nested bundles sign their own executables below, with their bundle IDs, so signing them here
		// as well only did the work twice. Bundles without readable info aren't in "folders" and keep this pass.
		set<string> setBundleExes;
		if (jvNode.has("folders")) {
			for (size_t i = 0; i < jvNode["folders"].size(); i++) {
				jvalue& jvSub = jvNode["folders"][i];
				string strSubPath = jvSub["path"];
				string strSubExe = jvSub["bundle_executable"];
				if (!strSubPath.empty() && !strSubExe.empty()) {
					setBundleExes.insert(strSubPath + "/" + strSubExe);
				}
			}
		}
		for (size_t i = 0; i < jvNode["files"].size(); i++) {
			string strFile = jvNode["files"][i];
			if (!strNodeExe.empty() && strFile == strOwnExe) {
				continue;
			}
			if (setBundleExes.count(strFile) > 0) {
				continue;
			}
			ZLog::PrintV(">>> SignFile: \t%s\n", strFile.c_str());
			ZMachO macho;
			if (macho.InitV("%s/%s", m_strAppFolder.c_str(), strFile.c_str())) {
				// PATCH(signet): upstream ignored this result, so an unsigned dylib still produced a "successful" IPA.
				if (!macho.Sign(m_pSignAsset, m_bForceSign, "", "", "", "")) {
					ZLog::ErrorV(">>> Can't sign: \t%s\n", strFile.c_str());
					return false;
				}
			} else {
				ZLog::WarnV(">>> Warning: Skipping non-Mach-O file: \t%s\n", strFile.c_str());
			}
		}
	}
	
	if (jvNode.has("folders")) {
		for (size_t i = 0; i < jvNode["folders"].size(); i++) {
			if (!SignNode(jvNode["folders"][i])) {
				return false;
			}
		}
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

	ZMachO macho;
	if (!macho.Init(strExePath.c_str())) {
		ZLog::ErrorV(">>> Can't parse BundleExecute file! %s\n", strExePath.c_str());
		// PATCH(signet): upstream returned success on iOS here, so a damaged main executable gave a "Done" IPA
		// (and Delete Original After Signing removed the source). Nested bundles are still skipped.
		return "/" != strFolder;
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

	// PATCH(signet): upstream used a substring replace, so renaming com.foo also rewrote com.foobar.ext and any
	// ID that merely contained com.foo. Only the old ID itself, or IDs under it (com.foo.widget), are renamed.
	auto renameId = [&](string& id) {
		if (id == strOldBundleId) {
			id = strNewBundleId;
		} else if (id.size() > strOldBundleId.size() && id.compare(0, strOldBundleId.size(), strOldBundleId) == 0 &&
				   id[strOldBundleId.size()] == '.') {
			id = strNewBundleId + id.substr(strOldBundleId.size());
		}
	};

	for (const string& strFolder: arrFolders) {
		jvalue jvInfo;
		if (!jvInfo.read_plist_from_file("%s/Info.plist", strFolder.c_str())) {
			ZLog::WarnV(">>> Can't find Plugin's Info.plist! %s\n", strFolder.c_str());
			continue;
		}

		string strOldPIBundleID = jvInfo["CFBundleIdentifier"];
		string strNewPIBundleID = strOldPIBundleID;
		renameId(strNewPIBundleID);
		jvInfo["CFBundleIdentifier"] = strNewPIBundleID;
		ZLog::PrintV(">>> BundleId: \t%s -> %s, Plugin\n", strOldPIBundleID.c_str(), strNewPIBundleID.c_str());

		if (jvInfo.has("WKCompanionAppBundleIdentifier")) {
			string strOldWKCBundleID = jvInfo["WKCompanionAppBundleIdentifier"];
			string strNewWKCBundleID = strOldWKCBundleID;
			renameId(strNewWKCBundleID);
			jvInfo["WKCompanionAppBundleIdentifier"] = strNewWKCBundleID;
			ZLog::PrintV(">>> BundleId: \t%s -> %s, Plugin-WKCompanionAppBundleIdentifier\n", strOldWKCBundleID.c_str(), strNewWKCBundleID.c_str());
		}

		if (jvInfo.has("NSExtension")) {
			if (jvInfo["NSExtension"].has("NSExtensionAttributes")) {
				if (jvInfo["NSExtension"]["NSExtensionAttributes"].has("WKAppBundleIdentifier")) {
					string strOldWKBundleID = jvInfo["NSExtension"]["NSExtensionAttributes"]["WKAppBundleIdentifier"];
					string strNewWKBundleID = strOldWKBundleID;
					renameId(strNewWKBundleID);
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
	if (NULL == m_pSignAsset) {
		return false;
	}

	if (!FindAppFolder(strFolder, m_strAppFolder)) {
		ZLog::ErrorV(">>> Can't find app folder! %s\n", strFolder.c_str());
		return false;
	}

	if (!m_strDigestCachePath.empty()) { // PATCH(signet)
		LoadDigests(m_strDigestCachePath, m_mapDigests);
	}

	ApplyAppModifications();

	if (!strBundleId.empty() || !strDisplayName.empty() || !strBundleVersion.empty()) {
		m_bForceSign = true;
		if (!ModifyBundleInfo(strBundleId, strBundleVersion, strDisplayName)) {
			return false;
		}
	}

	ZFile::RemoveFileV("%s/embedded.mobileprovision", m_strAppFolder.c_str());
	if (!pSignAsset->m_strProvData.empty()) {
		if (!bRemoveProvision) { // PATCH(signet): upstream fork inverted this, so the profile was never embedded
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
		// PATCH(signet): a cache that can't be saved only means hashing everything next time.
		if (!m_strDigestCachePath.empty() && !SaveDigests(m_strDigestCachePath, m_mapDigests)) {
			ZLog::WarnV(">>> Can't save the digest cache: %s\n", m_strDigestCachePath.c_str());
		}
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
