package api

import "github.com/gin-gonic/gin"

// registerConsoleAccountRoutes adds the console endpoints for limits, providers and signing in.
func (s *Server) registerConsoleAccountRoutes(mgmt *gin.RouterGroup) {
	mgmt.GET("/quota", s.mgmt.GetQuota)
	mgmt.POST("/quota/refresh", s.mgmt.PostQuotaRefresh)
	mgmt.GET("/quota/forecast", s.mgmt.GetQuotaForecast)
	mgmt.POST("/quota/start", s.mgmt.PostQuotaStart)
	mgmt.POST("/quota/use-reset", s.mgmt.PostQuotaUseReset)

	mgmt.GET("/providers", s.mgmt.GetProviders)
	mgmt.PATCH("/providers/status", s.mgmt.PatchProviderStatus)
	mgmt.GET("/provider-status", s.mgmt.GetProviderStatus)

	mgmt.POST("/device-sign-in", s.mgmt.PostDeviceSignIn)
	mgmt.POST("/auth-files/refresh", s.mgmt.PostAuthFileRefresh)

	mgmt.GET("/sync/accounts", s.mgmt.GetSyncAccounts)
	mgmt.PUT("/sync/accounts", s.mgmt.PutSyncAccount)
	mgmt.POST("/sync/provider-keys", s.mgmt.PostSyncProviderKey)
	mgmt.DELETE("/sync/provider-keys", s.mgmt.DeleteSyncProviderKey)

	mgmt.POST("/openai-compatibility", s.mgmt.PostOpenAICompat)
	mgmt.POST("/openai-compatibility/models", s.mgmt.PostOpenAICompatModels)

	s.mgmt.StartAccountChecks()
}

// StopAccountChecks ends the limit checks and saves the last readings.
func (s *Server) StopAccountChecks() {
	if s != nil && s.mgmt != nil {
		s.mgmt.StopAccountChecks()
	}
}
