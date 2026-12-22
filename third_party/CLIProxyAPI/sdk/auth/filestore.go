package auth

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v7/internal/privatefile"
	cliproxyauth "github.com/router-for-me/CLIProxyAPI/v7/sdk/cliproxy/auth"
	log "github.com/sirupsen/logrus"
)

// FileTokenStore persists token records and auth metadata using the filesystem as backing storage.
type FileTokenStore struct {
	mu      sync.Mutex
	known   map[string]map[string]any // each file as this process last saw or saved it
	dirLock sync.RWMutex
	baseDir string
}

// NewFileTokenStore creates a token store that saves credentials to disk through the
// TokenStorage implementation embedded in the token record.
func NewFileTokenStore() *FileTokenStore {
	return &FileTokenStore{}
}

// SetBaseDir updates the default directory used for auth JSON persistence when no explicit path is provided.
func (s *FileTokenStore) SetBaseDir(dir string) {
	s.dirLock.Lock()
	s.baseDir = strings.TrimSpace(dir)
	s.dirLock.Unlock()
}

// Save writes an account to its file. The app may have changed the file since this process
// read it, so changes are merged and a file it deleted stays deleted.
func (s *FileTokenStore) Save(ctx context.Context, auth *cliproxyauth.Auth) (string, error) {
	if auth == nil {
		return "", fmt.Errorf("auth filestore: auth is nil")
	}
	if auth.Storage == nil && auth.Metadata == nil {
		return "", fmt.Errorf("auth filestore: nothing to persist for %s", auth.ID)
	}

	path, err := s.resolveAuthPath(auth)
	if err != nil {
		return "", err
	}
	if path == "" {
		return "", fmt.Errorf("auth filestore: missing file path attribute for %s", auth.ID)
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	disk, err := readJSONFile(path)
	if err != nil {
		return "", fmt.Errorf("auth filestore: read existing failed: %w", err)
	}
	if auth.Disabled && disk == nil {
		return "", nil
	}

	if auth.Metadata == nil {
		auth.Metadata = make(map[string]any)
	}
	auth.Metadata["disabled"] = auth.Disabled

	// An account that was loaded from a file knows its path. A new sign-in does not.
	if auth.Storage != nil || auth.Attributes["path"] == "" {
		if err = s.saveSignIn(path, auth); err != nil {
			return "", err
		}
	} else if err = s.saveChanges(path, auth.Metadata, disk); err != nil {
		return "", err
	}

	if auth.Attributes == nil {
		auth.Attributes = make(map[string]string)
	}
	auth.Attributes["path"] = path

	if strings.TrimSpace(auth.FileName) == "" {
		auth.FileName = auth.ID
	}

	return path, nil
}

// saveSignIn writes a new sign-in, keeping only the settings of the one it replaces.
func (s *FileTokenStore) saveSignIn(path string, auth *cliproxyauth.Auth) error {
	unlock, err := lockFolderOf(path)
	if err != nil {
		return err
	}
	defer unlock()
	disk, err := readJSONFile(path)
	if err != nil {
		return fmt.Errorf("auth filestore: read existing failed: %w", err)
	}
	for _, field := range settingFields {
		if _, set := auth.Metadata[field]; !set && disk[field] != nil {
			auth.Metadata[field] = disk[field]
		}
	}

	if auth.Storage == nil {
		err = privatefile.WriteJSON(path, auth.Metadata)
	} else {
		// metadataSetter is implemented by the storages that keep extra fields.
		if setter, ok := auth.Storage.(interface{ SetMetadata(map[string]any) }); ok {
			setter.SetMetadata(auth.Metadata)
		}
		err = auth.Storage.SaveTokenToFile(path)
	}
	if err != nil {
		return fmt.Errorf("auth filestore: write file failed: %w", err)
	}
	if disk, err = readJSONFile(path); err != nil {
		return fmt.Errorf("auth filestore: read back failed: %w", err)
	}
	s.remember(path, disk)
	return nil
}

// saveChanges writes the fields this process changed. This runs after every request, so it
// takes the lock only when there is something to write.
func (s *FileTokenStore) saveChanges(path string, mine, disk map[string]any) error {
	base := s.known[path]
	merge := func() (map[string]any, bool) {
		if disk == nil {
			return mine, base == nil // deleted by someone else, unless it was never there
		}
		if len(disk) == 0 {
			return mine, true
		}
		merged := mergeAuthFile(base, mine, disk)
		return merged, !sameFields(merged, disk)
	}
	if _, changed := merge(); !changed {
		return nil
	}

	unlock, err := lockFolderOf(path)
	if err != nil {
		return err
	}
	defer unlock()
	if disk, err = readJSONFile(path); err != nil {
		return fmt.Errorf("auth filestore: read existing failed: %w", err)
	}
	merged, changed := merge()
	if !changed {
		return nil
	}
	if err = privatefile.WriteJSON(path, merged); err != nil {
		return fmt.Errorf("auth filestore: write file failed: %w", err)
	}
	// Not merged: what came from the file reaches this process when the watcher loads it.
	s.remember(path, mine)
	return nil
}

// Loaded tells the store that auth holds exactly what its file held just now.
func (s *FileTokenStore) Loaded(auth *cliproxyauth.Auth) {
	if auth == nil || auth.Attributes["path"] == "" || auth.Metadata == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.remember(auth.Attributes["path"], auth.Metadata)
}

func (s *FileTokenStore) remember(path string, content map[string]any) {
	if s.known == nil {
		s.known = make(map[string]map[string]any)
	}
	s.known[path] = maps.Clone(content)
}

func lockFolderOf(path string) (unlock func(), err error) {
	dir := filepath.Dir(path)
	if err = privatefile.EnsureDir(dir); err != nil {
		return nil, fmt.Errorf("auth filestore: create dir failed: %w", err)
	}
	if unlock, err = privatefile.LockAccounts(dir); err != nil {
		return nil, fmt.Errorf("auth filestore: lock failed: %w", err)
	}
	return unlock, nil
}

// readJSONFile returns nil without an error when the file does not exist. A file that is
// empty or damaged counts as empty, so saving repairs it.
func readJSONFile(path string) (map[string]any, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil, nil
		}
		return nil, err
	}
	content := map[string]any{}
	if err = json.Unmarshal(data, &content); err != nil || content == nil {
		return map[string]any{}, nil
	}
	return content, nil
}

// List enumerates all auth JSON files under the configured directory.
func (s *FileTokenStore) List(ctx context.Context) ([]*cliproxyauth.Auth, error) {
	dir := s.baseDirSnapshot()
	if dir == "" {
		return nil, fmt.Errorf("auth filestore: directory not configured")
	}
	entries := make([]*cliproxyauth.Auth, 0)
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if d.IsDir() {
			return nil
		}
		if !strings.HasSuffix(strings.ToLower(d.Name()), ".json") {
			return nil
		}
		auth, err := s.readAuthFile(path, dir)
		if err != nil {
			log.WithError(err).Errorf("skipping the account file %s", filepath.Base(path))
			return nil
		}
		s.Loaded(auth)
		if auth != nil {
			entries = append(entries, auth)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return entries, nil
}

// Delete removes the auth file.
func (s *FileTokenStore) Delete(ctx context.Context, id string) error {
	id = strings.TrimSpace(id)
	if id == "" {
		return fmt.Errorf("auth filestore: id is empty")
	}
	path, err := s.resolveDeletePath(id)
	if err != nil {
		return err
	}
	if err = os.Remove(path); err != nil && !os.IsNotExist(err) {
		return fmt.Errorf("auth filestore: delete failed: %w", err)
	}
	s.mu.Lock()
	s.remember(path, map[string]any{}) // known to be gone, so a late save does not bring it back
	s.mu.Unlock()
	return nil
}

func (s *FileTokenStore) resolveDeletePath(id string) (string, error) {
	if strings.ContainsRune(id, os.PathSeparator) || filepath.IsAbs(id) {
		return id, nil
	}
	dir := s.baseDirSnapshot()
	if dir == "" {
		return "", fmt.Errorf("auth filestore: directory not configured")
	}
	return filepath.Join(dir, id), nil
}

func (s *FileTokenStore) readAuthFile(path, baseDir string) (*cliproxyauth.Auth, error) {
	// Dot files hold app bookkeeping, such as deleted-seat tombstones, not logins.
	if strings.HasPrefix(filepath.Base(path), ".") {
		return nil, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read file: %w", err)
	}
	if len(data) == 0 {
		return nil, nil
	}
	metadata := make(map[string]any)
	if err = json.Unmarshal(data, &metadata); err != nil {
		return nil, fmt.Errorf("unmarshal auth json: %w", err)
	}
	provider, _ := metadata["type"].(string)
	if strings.TrimSpace(provider) == "" {
		return nil, nil
	}
	if provider == "antigravity" || provider == "gemini" {
		projectID := ""
		if pid, ok := metadata["project_id"].(string); ok {
			projectID = strings.TrimSpace(pid)
		}
		if projectID == "" {
			accessToken := extractAccessToken(metadata)
			// For gemini type, the stored access_token is likely expired (~1h lifetime).
			// Refresh it using the long-lived refresh_token before querying.
			if provider == "gemini" {
				if tokenMap, ok := metadata["token"].(map[string]any); ok {
					if refreshed, errRefresh := refreshGeminiAccessToken(tokenMap, http.DefaultClient); errRefresh == nil {
						accessToken = refreshed
					}
				}
			}
			if accessToken != "" {
				fetchedProjectID, errFetch := FetchAntigravityProjectID(context.Background(), accessToken, http.DefaultClient)
				if errFetch == nil && strings.TrimSpace(fetchedProjectID) != "" {
					metadata["project_id"] = strings.TrimSpace(fetchedProjectID)
					if errWrite := privatefile.WriteJSON(path, metadata); errWrite != nil {
						log.WithError(errWrite).Warnf("failed to save the project of %s", filepath.Base(path))
					}
				}
			}
		}
	}
	info, err := os.Stat(path)
	if err != nil {
		return nil, fmt.Errorf("stat file: %w", err)
	}
	id := s.idFor(path, baseDir)
	disabled, _ := metadata["disabled"].(bool)
	status := cliproxyauth.StatusActive
	if disabled {
		status = cliproxyauth.StatusDisabled
	}
	auth := &cliproxyauth.Auth{
		ID:               id,
		Provider:         provider,
		FileName:         id,
		Label:            s.labelFor(metadata),
		Status:           status,
		Disabled:         disabled,
		Attributes:       map[string]string{"path": path},
		Metadata:         metadata,
		CreatedAt:        info.ModTime(),
		UpdatedAt:        info.ModTime(),
		LastRefreshedAt:  time.Time{},
		NextRefreshAfter: time.Time{},
	}
	if email, ok := metadata["email"].(string); ok && email != "" {
		auth.Attributes["email"] = email
	}
	cliproxyauth.ApplyCustomHeadersFromMetadata(auth)
	return auth, nil
}

func (s *FileTokenStore) idFor(path, baseDir string) string {
	id := path
	if baseDir != "" {
		if rel, errRel := filepath.Rel(baseDir, path); errRel == nil && rel != "" {
			id = rel
		}
	}
	// On Windows, normalize ID casing to avoid duplicate auth entries caused by case-insensitive paths.
	if runtime.GOOS == "windows" {
		id = strings.ToLower(id)
	}
	return id
}

func (s *FileTokenStore) resolveAuthPath(auth *cliproxyauth.Auth) (string, error) {
	if auth == nil {
		return "", fmt.Errorf("auth filestore: auth is nil")
	}
	if auth.Attributes != nil {
		if p := strings.TrimSpace(auth.Attributes["path"]); p != "" {
			return p, nil
		}
	}
	if fileName := strings.TrimSpace(auth.FileName); fileName != "" {
		if filepath.IsAbs(fileName) {
			return fileName, nil
		}
		if dir := s.baseDirSnapshot(); dir != "" {
			return filepath.Join(dir, fileName), nil
		}
		return fileName, nil
	}
	if auth.ID == "" {
		return "", fmt.Errorf("auth filestore: missing id")
	}
	if filepath.IsAbs(auth.ID) {
		return auth.ID, nil
	}
	dir := s.baseDirSnapshot()
	if dir == "" {
		return "", fmt.Errorf("auth filestore: directory not configured")
	}
	return filepath.Join(dir, auth.ID), nil
}

func (s *FileTokenStore) labelFor(metadata map[string]any) string {
	if metadata == nil {
		return ""
	}
	if v, ok := metadata["label"].(string); ok && v != "" {
		return v
	}
	if v, ok := metadata["email"].(string); ok && v != "" {
		return v
	}
	if project, ok := metadata["project_id"].(string); ok && project != "" {
		return project
	}
	return ""
}

func (s *FileTokenStore) baseDirSnapshot() string {
	s.dirLock.RLock()
	defer s.dirLock.RUnlock()
	return s.baseDir
}

func extractAccessToken(metadata map[string]any) string {
	if at, ok := metadata["access_token"].(string); ok {
		if v := strings.TrimSpace(at); v != "" {
			return v
		}
	}
	if tokenMap, ok := metadata["token"].(map[string]any); ok {
		if at, ok := tokenMap["access_token"].(string); ok {
			if v := strings.TrimSpace(at); v != "" {
				return v
			}
		}
	}
	return ""
}

func refreshGeminiAccessToken(tokenMap map[string]any, httpClient *http.Client) (string, error) {
	refreshToken, _ := tokenMap["refresh_token"].(string)
	clientID, _ := tokenMap["client_id"].(string)
	clientSecret, _ := tokenMap["client_secret"].(string)
	tokenURI, _ := tokenMap["token_uri"].(string)

	if refreshToken == "" || clientID == "" || clientSecret == "" {
		return "", fmt.Errorf("missing refresh credentials")
	}
	if tokenURI == "" {
		tokenURI = "https://oauth2.googleapis.com/token"
	}

	data := url.Values{
		"grant_type":    {"refresh_token"},
		"refresh_token": {refreshToken},
		"client_id":     {clientID},
		"client_secret": {clientSecret},
	}

	resp, err := httpClient.PostForm(tokenURI, data)
	if err != nil {
		return "", fmt.Errorf("refresh request: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()

	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("refresh failed: status %d", resp.StatusCode)
	}

	var result map[string]any
	if errUnmarshal := json.Unmarshal(body, &result); errUnmarshal != nil {
		return "", fmt.Errorf("decode refresh response: %w", errUnmarshal)
	}

	newAccessToken, _ := result["access_token"].(string)
	if newAccessToken == "" {
		return "", fmt.Errorf("no access_token in refresh response")
	}

	tokenMap["access_token"] = newAccessToken
	return newAccessToken, nil
}
