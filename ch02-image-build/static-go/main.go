// 정적 Binary Image 비교용: 단축 코드 하나만 Redirect하는 작은 서버.
package main

import "net/http"

func main() {
	http.HandleFunc("/a1b2c3", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "https://www.example.com/docs/start", http.StatusFound)
	})
	http.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte("ok\n"))
	})
	http.ListenAndServe(":8000", nil)
}
