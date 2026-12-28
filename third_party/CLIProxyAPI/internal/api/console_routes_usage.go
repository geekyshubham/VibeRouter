package api

import "github.com/gin-gonic/gin"

// registerConsoleUsageRoutes adds the console endpoints for usage, prices and console settings.
func (s *Server) registerConsoleUsageRoutes(mgmt *gin.RouterGroup) {
	mgmt.GET("/usage/summary", s.mgmt.GetUsageSummary)
	mgmt.GET("/usage/rows", s.mgmt.GetUsageRows)
	mgmt.GET("/usage/requests", s.mgmt.GetUsageRequests)
	mgmt.DELETE("/usage", s.mgmt.DeleteUsage)
	mgmt.GET("/pricing", s.mgmt.GetPricing)
	mgmt.POST("/pricing/refresh", s.mgmt.RefreshPricing)
	mgmt.GET("/console-settings", s.mgmt.GetConsoleSettings)
	mgmt.PATCH("/console-settings", s.mgmt.PatchConsoleSettings)
}

// StartConsoleUsage records requests and their cost until StopConsoleUsage.
func (s *Server) StartConsoleUsage() {
	if s != nil && s.mgmt != nil {
		s.mgmt.StartConsoleUsage()
	}
}

// StopConsoleUsage writes the last records to disk. Call it after the usage manager has stopped.
func (s *Server) StopConsoleUsage() {
	if s != nil && s.mgmt != nil {
		s.mgmt.StopConsoleUsage()
	}
}
