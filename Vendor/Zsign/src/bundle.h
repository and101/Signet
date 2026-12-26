#pragma once
#include "common.h"
#include "json.h"
#include "openssl.h"
#include <vector>
#include <list>
#include <set>
#include <map>

class ZBundle
{
public:
	ZBundle();

public:
	bool SignFolder(ZSignAsset* pSignAsset,
					const string& strFolder,
					const string& strBundleId,
					const string& strBundleVersion,
					const string& strDisplayName,
					const vector<string>& arrDylibFiles,
					const vector<string>& arrRemoveDylibNames,
					bool bForce,
					bool bWeakInject,
					bool bEnableCache,
					bool bRemoveProvision);

	bool SignFolder(list<ZSignAsset>* pSignAssets,
					const string& strFolder,
					const string& strBundleId,
					const string& strBundleVersion,
					const string& strDisplayName,
					const vector<string>& arrDylibFiles,
					const vector<string>& arrRemoveDylibNames,
					bool bForce,
					bool bWeakInject,
					bool bEnableCache,
					bool bRemoveProvision = false);

	// PATCH(signet): resource digests, keyed by path inside the .app and checked against each file's size and
	// modification time. Loaded from and saved to this file when set, so unchanged files aren't hashed again.
	void SetDigestCache(const string& strPath) { m_strDigestCachePath = strPath; }

	// PATCH(signet): fills the digest cache for an app that hasn't been signed yet (resource files only, not Mach-O
	// files or links). CancelPrehash stops every one whose ticket was taken before it; those save nothing.
	static uint64_t PrehashTicket();
	static void CancelPrehash();
	static bool PrehashFolder(const string& strAppFolder, const string& strCachePath, uint64_t uTicket);

	struct FileDigest {
		int64_t size = 0;
		int64_t mtimeSec = 0;
		int64_t mtimeNsec = 0;
		string sha1;
		string sha256;
	};

private:
	static bool HashFiles(const string& strAppFolder, const vector<string>& arrRelPaths, map<string, FileDigest>& mapDigests,
						  vector<pair<string, string>>& arrResults, const std::function<bool()>& fnCancelled = nullptr,
						  bool* pChanged = NULL);
	static void LoadDigests(const string& strPath, map<string, FileDigest>& mapDigests);
	static bool SaveDigests(const string& strPath, const map<string, FileDigest>& mapDigests, const uint64_t* pTicket = NULL);

private:
	bool SignNode(jvalue& jvNode);
	void GetNodeChangedFiles(jvalue& jvNode, bool dontGenerateEmbeddedMobileProvision);
	void GetChangedFiles(jvalue& jvNode, vector<string>& arrChangedFiles);
	bool ModifyPluginsBundleId(const string& strOldBundleId, const string& strNewBundleId);
	bool ModifyBundleInfo(const string& strBundleId, const string& strBundleVersion, const string& strDisplayName);

private:
	bool FindAppFolder(const string& strFolder, string& strAppFolder);
	bool GetObjectsToSign(const string& strFolder, jvalue& jvInfo);
	bool GetSignFolderInfo(const string& strFolder, jvalue& jvNode, bool bGetName = false);

private:
	bool GenerateCodeResources(const string& strFolder, jvalue& jvCodeRes);

private:
	bool			m_bForceSign;
	bool			m_bWeakInject;
	bool			m_bRemoveProvision;
	ZSignAsset*		m_pSignAsset;
	list<ZSignAsset>*	m_pSignAssets;
	vector<string>	m_arrInjectDylibs;
	set<string>		m_setRemoveDylibs;
	map<string, FileDigest>	m_mapDigests;
	string			m_strDigestCachePath;

private:
	void ApplyAppModifications();

public:
	bool		m_bEnableDocuments;
	string		m_strMinVersion;
	bool		m_bRemoveExtensions;
	bool		m_bRemoveWatchApp;
	bool		m_bRemoveUISupportedDevices;
	string			m_strAppFolder;
};
