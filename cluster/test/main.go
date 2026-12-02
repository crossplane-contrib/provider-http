package main

import (
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/gorilla/mux"
)

const SecretKey = "my-secret-value"

// In-memory data store. Handlers run concurrently, so every access must hold
// dataStoreMu.
var (
	dataStore   = make(map[string]map[string]interface{})
	dataStoreMu sync.RWMutex

	// nextUserID allocates monotonic user ids. Deriving an id from
	// len(dataStore) reuses ids after a delete, which lets concurrently tested
	// resources observe each other's users.
	nextUserID atomic.Int64

	// Locks model a device that refuses a configuration change once with
	// 409 lock-denied (e.g. Cisco IOS XE) and accepts it when it is sent again.
	// Each distinct "revision" of a lock is refused exactly once, and so is
	// the first DELETE of each lock.
	locks             = make(map[string]map[string]interface{})
	refusedLockRev    = make(map[string]bool)
	refusedLockDelete = make(map[string]bool)
	locksMu           sync.Mutex
)

// snapshotUser copies a user so it can be serialized after the lock is released.
func snapshotUser(user User) User {
	copied := make(User, len(user))
	for key, value := range user {
		copied[key] = value
	}
	return copied
}

// User represents a user object
type User map[string]interface{}

// Response represents an API response
type Response struct {
	Message string `json:"message,omitempty"`
	Error   string `json:"error,omitempty"`
}

// LoginResponse represents the login response
type LoginResponse struct {
	Token string `json:"token"`
}

// NotifyResponse represents the notify response
type NotifyResponse struct {
	ID     int                    `json:"id"`
	Status string                 `json:"status"`
	Test   map[string]interface{} `json:"test"`
}

// Authorization middleware
func requireAuthorization(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		authHeader := r.Header.Get("Authorization")
		if authHeader == "" {
			writeErrorResponse(w, "Unauthorized", http.StatusUnauthorized)
			return
		}

		var token string
		if strings.HasPrefix(authHeader, "Bearer ") {
			token = strings.TrimPrefix(authHeader, "Bearer ")
		} else if strings.HasPrefix(authHeader, "Basic ") {
			token = strings.TrimPrefix(authHeader, "Basic ")
		} else {
			writeErrorResponse(w, "Unauthorized", http.StatusUnauthorized)
			return
		}

		if token != SecretKey {
			writeErrorResponse(w, "Unauthorized", http.StatusUnauthorized)
			return
		}

		next(w, r)
	}
}

// Logging middleware
func loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		log.Printf("[%s] %s %s - Headers: %v", r.Method, r.URL.Path, r.RemoteAddr, r.Header)
		next.ServeHTTP(w, r)
	})
}

// Custom header middleware
func addCustomHeader(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Secret-Header", "YourSecretValue")
		next.ServeHTTP(w, r)
	})
}

// Helper function to write JSON responses
func writeJSONResponse(w http.ResponseWriter, data interface{}, statusCode int) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(statusCode)
	json.NewEncoder(w).Encode(data)
}

// Helper function to write error responses
func writeErrorResponse(w http.ResponseWriter, message string, statusCode int) {
	writeJSONResponse(w, Response{Error: message}, statusCode)
}

// GET /v1/users/{user_id}
func getUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	userID := vars["user_id"]

	dataStoreMu.RLock()
	user, exists := dataStore[userID]
	if exists {
		user = snapshotUser(user)
	}
	dataStoreMu.RUnlock()

	if !exists {
		writeErrorResponse(w, "User not found", http.StatusNotFound)
		return
	}

	fmt.Println(user) // Equivalent to Python's print(user)
	writeJSONResponse(w, user, http.StatusOK)
}

// POST /v1/users
func createUser(w http.ResponseWriter, r *http.Request) {
	var user User
	if err := json.NewDecoder(r.Body).Decode(&user); err != nil {
		writeErrorResponse(w, fmt.Sprintf("Invalid JSON: %v", err), http.StatusBadRequest)
		return
	}

	userID := strconv.FormatInt(nextUserID.Add(1), 10)
	user["id"] = userID

	dataStoreMu.Lock()
	dataStore[userID] = user
	created := snapshotUser(user)
	dataStoreMu.Unlock()

	writeJSONResponse(w, created, http.StatusCreated)
}

// PUT /v1/users/{user_id}
func updateUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	userID := vars["user_id"]

	var userUpdates User
	if err := json.NewDecoder(r.Body).Decode(&userUpdates); err != nil {
		writeErrorResponse(w, fmt.Sprintf("Invalid JSON: %v", err), http.StatusBadRequest)
		return
	}

	dataStoreMu.Lock()
	existingUser, exists := dataStore[userID]
	var updated User
	if exists {
		// Update the existing user with new fields
		for key, value := range userUpdates {
			existingUser[key] = value
		}
		updated = snapshotUser(existingUser)
	}
	dataStoreMu.Unlock()

	if !exists {
		writeErrorResponse(w, "User not found", http.StatusNotFound)
		return
	}

	writeJSONResponse(w, updated, http.StatusOK)
}

// DELETE /v1/users/{user_id}
func deleteUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	userID := vars["user_id"]

	dataStoreMu.Lock()
	_, exists := dataStore[userID]
	delete(dataStore, userID)
	dataStoreMu.Unlock()

	if !exists {
		writeErrorResponse(w, "user_id not found", http.StatusNotFound)
		return
	}

	writeJSONResponse(w, Response{Message: "User deleted"}, http.StatusOK)
}

// POST /v1/login
func obtainToken(w http.ResponseWriter, r *http.Request) {
	writeJSONResponse(w, LoginResponse{Token: SecretKey}, http.StatusCreated)
}

// POST /v1/notify
func notify(w http.ResponseWriter, r *http.Request) {
	response := NotifyResponse{
		ID:     123,
		Status: "sent",
		Test: map[string]interface{}{
			"one": "one",
			"two": "two",
			"nested": map[string]interface{}{
				"try": "try",
			},
		},
	}
	writeJSONResponse(w, response, http.StatusCreated)
}

// POST /v1/error - Return 500 for testing error handling paths
func errorEndpoint(w http.ResponseWriter, r *http.Request) {
	writeJSONResponse(w, Response{Error: "internal server error"}, http.StatusInternalServerError)
}

// PUT /v1/locks/{lock_id} - Refuses the first PUT of each body "revision"
// with 409 lock-denied, then stores the body: 201 when new, 200 otherwise.
// verify-lock-denied-retry.sh times the gap between the refusal and the retry.
func putLock(w http.ResponseWriter, r *http.Request) {
	lockID := mux.Vars(r)["lock_id"]

	var body map[string]interface{}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeErrorResponse(w, fmt.Sprintf("Invalid JSON: %v", err), http.StatusBadRequest)
		return
	}
	refusalKey := fmt.Sprintf("%s\x00%v", lockID, body["revision"])

	locksMu.Lock()
	if !refusedLockRev[refusalKey] {
		refusedLockRev[refusalKey] = true
		locksMu.Unlock()
		writeErrorResponse(w, "lock-denied", http.StatusConflict)
		return
	}
	_, existed := locks[lockID]
	locks[lockID] = body
	stored := snapshotUser(body)
	locksMu.Unlock()

	status := http.StatusCreated
	if existed {
		status = http.StatusOK
	}
	writeJSONResponse(w, stored, status)
}

// GET /v1/locks/{lock_id}
func getLock(w http.ResponseWriter, r *http.Request) {
	lockID := mux.Vars(r)["lock_id"]

	locksMu.Lock()
	body, exists := locks[lockID]
	if exists {
		body = snapshotUser(body)
	}
	locksMu.Unlock()

	if !exists {
		writeErrorResponse(w, "lock not found", http.StatusNotFound)
		return
	}
	writeJSONResponse(w, body, http.StatusOK)
}

// DELETE /v1/locks/{lock_id} - Refuses the first DELETE of each lock with 409
// lock-denied, then deletes it.
func deleteLock(w http.ResponseWriter, r *http.Request) {
	lockID := mux.Vars(r)["lock_id"]

	locksMu.Lock()
	if !refusedLockDelete[lockID] {
		refusedLockDelete[lockID] = true
		locksMu.Unlock()
		writeErrorResponse(w, "lock-denied", http.StatusConflict)
		return
	}
	_, exists := locks[lockID]
	delete(locks, lockID)
	locksMu.Unlock()

	if !exists {
		writeErrorResponse(w, "lock not found", http.StatusNotFound)
		return
	}
	writeJSONResponse(w, Response{Message: "lock deleted"}, http.StatusOK)
}

// GET /v1/resource/{resource_id} - Returns 404 for testing allowedStatusCodes
func checkResource(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	resourceID := vars["resource_id"]

	// Return 404 with a descriptive message
	writeJSONResponse(w, Response{
		Message: fmt.Sprintf("Resource %s not found", resourceID),
	}, http.StatusNotFound)
}

// newRouter builds the router with all routes and middleware registered.
func newRouter() *mux.Router {
	r := mux.NewRouter()

	// Apply logging middleware to all routes
	r.Use(loggingMiddleware)
	// Apply custom header middleware to all routes
	r.Use(addCustomHeader)

	// User routes with authorization
	r.HandleFunc("/v1/users/{user_id}", requireAuthorization(getUser)).Methods("GET")
	r.HandleFunc("/v1/users", requireAuthorization(createUser)).Methods("POST")
	r.HandleFunc("/v1/users/{user_id}", requireAuthorization(updateUser)).Methods("PUT")
	r.HandleFunc("/v1/users/{user_id}", requireAuthorization(deleteUser)).Methods("DELETE")

	// Login route with authorization
	r.HandleFunc("/v1/login", requireAuthorization(obtainToken)).Methods("POST")

	// Notify route with authorization
	r.HandleFunc("/v1/notify", requireAuthorization(notify)).Methods("POST")

	// Error route (returns 500) - with authorization.
	// The {error_id} variant lets each tested resource own a distinct path:
	// verify-error-status.sh counts provider requests by path in the shared
	// test-server log, so two resources posting to the same path would each
	// see the other's retries.
	r.HandleFunc("/v1/error", requireAuthorization(errorEndpoint)).Methods("POST")
	r.HandleFunc("/v1/error/{error_id}", requireAuthorization(errorEndpoint)).Methods("POST")

	// Lock routes: each body "revision", and each lock's first DELETE, is
	// refused once with 409 lock-denied.
	r.HandleFunc("/v1/locks/{lock_id}", requireAuthorization(putLock)).Methods("PUT")
	r.HandleFunc("/v1/locks/{lock_id}", requireAuthorization(getLock)).Methods("GET")
	r.HandleFunc("/v1/locks/{lock_id}", requireAuthorization(deleteLock)).Methods("DELETE")

	// Resource check route (returns 404) - with authorization
	r.HandleFunc("/v1/resource/{resource_id}", requireAuthorization(checkResource)).Methods("GET")

	return r
}

func main() {
	fmt.Println("Server starting on :5000...")
	log.Fatal(http.ListenAndServe(":5000", newRouter()))
}
