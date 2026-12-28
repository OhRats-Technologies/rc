package server

func (s *Server) ensurePersonalWorkspace(userID string) error {
	if s.auth == nil {
		return nil
	}
	workspaces, err := s.auth.WorkspacesForUser(userID)
	if err != nil {
		return err
	}
	if len(workspaces) > 0 {
		return nil
	}
	_, err = s.auth.CreateWorkspace("Personal", userID)
	return err
}
