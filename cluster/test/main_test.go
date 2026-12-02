package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// doRequest sends an authorized request through the router and returns the recorder.
func doRequest(t *testing.T, router http.Handler, method, path, body string) *httptest.ResponseRecorder {
	t.Helper()

	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+SecretKey)
	req.Header.Set("Content-Type", "application/json")

	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	return rec
}

// resetStore clears global state so tests do not leak into each other.
func resetStore() {
	dataStoreMu.Lock()
	dataStore = make(map[string]map[string]interface{})
	dataStoreMu.Unlock()
	nextUserID.Store(0)
}

// TestConcurrentUsersUniqueIDs asserts that concurrent creates never hand out the
// same id, including while other users are being deleted. Uptest applies every
// example in a single step, so the provider drives these handlers in parallel and
// an id collision would make one tested resource observe another's user.
func TestConcurrentUsersUniqueIDs(t *testing.T) {
	resetStore()
	router := newRouter()

	const workers = 25
	ids := make(chan string, workers)

	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()

			body := fmt.Sprintf(`{"username":"user-%d","age":30}`, i)
			rec := doRequest(t, router, http.MethodPost, "/v1/users", body)
			if rec.Code != http.StatusCreated {
				t.Errorf("create: got status %d, want %d", rec.Code, http.StatusCreated)
				return
			}

			var created map[string]interface{}
			if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
				t.Errorf("create: cannot decode response: %v", err)
				return
			}

			id, ok := created["id"].(string)
			if !ok {
				t.Errorf("create: response has no string id: %v", created)
				return
			}
			ids <- id

			// Delete half of them, so a len()-derived id would start reusing ids.
			if i%2 == 0 {
				doRequest(t, router, http.MethodDelete, "/v1/users/"+id, "")
			}
		}(i)
	}
	wg.Wait()
	close(ids)

	seen := make(map[string]bool, workers)
	for id := range ids {
		if seen[id] {
			t.Fatalf("id %q was handed out more than once", id)
		}
		seen[id] = true
	}

	if len(seen) != workers {
		t.Fatalf("got %d distinct ids, want %d", len(seen), workers)
	}
}

// TestUpdateUserPersists asserts that a PUT is reflected by a subsequent GET,
// which is what the drift-correction e2e test relies on to observe convergence.
func TestUpdateUserPersists(t *testing.T) {
	resetStore()
	router := newRouter()

	rec := doRequest(t, router, http.MethodPost, "/v1/users", `{"username":"mock_user","age":30}`)
	if rec.Code != http.StatusCreated {
		t.Fatalf("create: got status %d, want %d", rec.Code, http.StatusCreated)
	}

	var created map[string]interface{}
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatalf("create: cannot decode response: %v", err)
	}
	id := created["id"].(string)

	if rec := doRequest(t, router, http.MethodPut, "/v1/users/"+id, `{"age":31}`); rec.Code != http.StatusOK {
		t.Fatalf("update: got status %d, want %d", rec.Code, http.StatusOK)
	}

	rec = doRequest(t, router, http.MethodGet, "/v1/users/"+id, "")
	if rec.Code != http.StatusOK {
		t.Fatalf("get: got status %d, want %d", rec.Code, http.StatusOK)
	}

	var fetched map[string]interface{}
	if err := json.Unmarshal(rec.Body.Bytes(), &fetched); err != nil {
		t.Fatalf("get: cannot decode response: %v", err)
	}
	if got := fetched["age"]; got != float64(31) {
		t.Fatalf("get: age is %v, want 31", got)
	}
}

// TestDeleteUserNotFound asserts deleting an unknown user still reports 404 after
// the locking rework.
func TestDeleteUserNotFound(t *testing.T) {
	resetStore()

	rec := doRequest(t, newRouter(), http.MethodDelete, "/v1/users/does-not-exist", "")
	if rec.Code != http.StatusNotFound {
		t.Fatalf("delete: got status %d, want %d", rec.Code, http.StatusNotFound)
	}
}

// TestErrorEndpointPaths asserts both the bare and per-resource error paths
// return 500. Each tested resource needs its own path because
// verify-error-status.sh counts provider requests by path in the shared
// test-server log; sharing one path makes two resources count each other's
// retries.
func TestErrorEndpointPaths(t *testing.T) {
	router := newRouter()

	for _, path := range []string{"/v1/error", "/v1/error/cluster", "/v1/error/namespaced"} {
		rec := doRequest(t, router, http.MethodPost, path, `{}`)
		if rec.Code != http.StatusInternalServerError {
			t.Errorf("%s: got status %d, want %d", path, rec.Code, http.StatusInternalServerError)
		}
	}
}

// TestLockRefusesEachRevisionOnce asserts the lock endpoint refuses the first
// PUT of every revision, and the first DELETE, with 409 and accepts the repeat,
// which is what verify-lock-denied-retry.sh relies on for CREATE, UPDATE and
// REMOVE.
func TestLockRefusesEachRevisionOnce(t *testing.T) {
	router := newRouter()
	path := "/v1/locks/unit-test"

	steps := []struct {
		method, body string
		want         int
	}{
		{http.MethodGet, "", http.StatusNotFound},
		{http.MethodPut, `{"revision":"1"}`, http.StatusConflict},
		{http.MethodGet, "", http.StatusNotFound},
		{http.MethodPut, `{"revision":"1"}`, http.StatusCreated},
		{http.MethodPut, `{"revision":"1"}`, http.StatusOK},
		{http.MethodPut, `{"revision":"2"}`, http.StatusConflict},
		{http.MethodPut, `{"revision":"2"}`, http.StatusOK},
		{http.MethodGet, "", http.StatusOK},
		{http.MethodDelete, "", http.StatusConflict},
		{http.MethodGet, "", http.StatusOK},
		{http.MethodDelete, "", http.StatusOK},
		{http.MethodGet, "", http.StatusNotFound},
		{http.MethodDelete, "", http.StatusNotFound},
	}
	for i, s := range steps {
		rec := doRequest(t, router, s.method, path, s.body)
		if rec.Code != s.want {
			t.Fatalf("step %d %s %s: got status %d, want %d (body %s)", i, s.method, s.body, rec.Code, s.want, rec.Body.String())
		}
	}

	rec := doRequest(t, router, http.MethodGet, "/v1/locks/other", "")
	if rec.Code != http.StatusNotFound {
		t.Fatalf("other lock: got status %d, want %d", rec.Code, http.StatusNotFound)
	}
}
